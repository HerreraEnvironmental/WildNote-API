library(httr)
library(jsonlite)
library(dplyr)
library(yaml)
library(AzureAuth)

readRenviron(".env")
api_key  <- Sys.getenv("WILDNOTE_API_KEY")
base_url <- "https://web.wildnoteapp.com/api/developer/v1"

# Load config
config <- read_yaml("config.yaml")

# Null coalescing helper
`%||%` <- function(a, b) if (is.null(a)) b else a

# ── SharePoint Auth ───────────────────────────────────────────────────────────

get_sharepoint_token <- function() {
  get_azure_token(
    resource  = "https://graph.microsoft.com/",
    tenant    = Sys.getenv("AZURE_TENANT_ID"),
    app       = "04b07795-8ddb-461a-bbee-02f9e1bf7b46",
    auth_type = "device_code"
  )
}

get_sharepoint_drive_id <- function(sharepoint_site, token) {
  site_path <- gsub("https://herrerainc.sharepoint.com", "", sharepoint_site)
  
  site_result <- GET(
    url     = paste0("https://graph.microsoft.com/v1.0/sites/herrerainc.sharepoint.com:", site_path),
    add_headers(Authorization = paste("Bearer", token$credentials$access_token))
  )
  if (status_code(site_result) != 200) {
    warning("Could not find SharePoint site: ", sharepoint_site)
    return(NULL)
  }
  site_id <- content(site_result)$id
  
  drives_result <- GET(
    url     = paste0("https://graph.microsoft.com/v1.0/sites/", site_id, "/drives"),
    add_headers(Authorization = paste("Bearer", token$credentials$access_token))
  )
  drives         <- content(drives_result)$value
  internal_drive <- Filter(function(d) grepl("Internal", d$name), drives)
  
  if (length(internal_drive) == 0) {
    warning("Could not find Internal drive for: ", sharepoint_site)
    return(NULL)
  }
  internal_drive[[1]]$id
}

# ── SharePoint Upload ─────────────────────────────────────────────────────────

upload_to_sharepoint <- function(file_content, filename, folder_path, drive_id, token) {
  result <- PUT(
    url     = paste0(
      "https://graph.microsoft.com/v1.0/drives/", drive_id,
      "/root:/", folder_path, "/", filename, ":/content"
    ),
    add_headers(
      Authorization  = paste("Bearer", token$credentials$access_token),
      `Content-Type` = "application/octet-stream"
    ),
    body = file_content
  )
  
  if (!status_code(result) %in% c(200, 201)) {
    cat("\n")
    warning("  Failed to upload: ", filename, " — HTTP ", status_code(result))
    print(content(result))
  }
}

upload_csv_to_sharepoint <- function(df, filename, folder_path, drive_id, token) {
  tmp <- tempfile(fileext = ".csv", tmpdir = tempdir())
  dir.create(dirname(tmp), recursive = TRUE, showWarnings = FALSE)
  write.csv(df, tmp, row.names = FALSE)
  file_content <- readBin(tmp, "raw", file.size(tmp))
  file.remove(tmp)
  upload_to_sharepoint(file_content, filename, folder_path, drive_id, token)
  message("  Uploaded to SharePoint: ", folder_path, "/", filename)
}

check_sharepoint_file_exists <- function(filename, folder_path, drive_id, token) {
  result <- GET(
    url     = paste0(
      "https://graph.microsoft.com/v1.0/drives/", drive_id,
      "/root:/", folder_path, "/", filename
    ),
    add_headers(Authorization = paste("Bearer", token$credentials$access_token))
  )
  status_code(result) == 200
}

# ── Photo Upload ──────────────────────────────────────────────────────────────

upload_photos_to_sharepoint <- function(photos_df, proj, form_name, drive_id, token) {
  
  safe_form_name   <- gsub("[^a-zA-Z0-9_-]", "_", form_name)
  total_photos     <- nrow(photos_df)
  saved   <- 0
  skipped <- 0
  failed  <- 0
  
  caption_counters <- list()
  
  for (i in seq_len(total_photos)) {
    row <- photos_df[i, ]
    
    survey_folder <- paste0(row$date, "_", row$survey_id)
    
    # Build caption
    caption <- trimws(row$photo_caption)
    if (is.na(caption) || caption == "") {
      survey_key <- as.character(row$survey_id)
      caption_counters[[survey_key]] <- (caption_counters[[survey_key]] %||% 0) + 1
      caption <- paste0("photo_", caption_counters[[survey_key]])
    } else {
      caption <- gsub("[^a-zA-Z0-9_-]", "_", caption)
      caption <- substr(caption, 1, 15)
    }
    
    filename    <- paste0(proj$project_code, "_", row$date, "_", caption, ".jpg")
    folder_path <- paste0(proj$sharepoint_folder, "/", safe_form_name, "/photos/", survey_folder)
    
    # Update progress bar
    cat(sprintf("\r  Photos: %d of %d (%d uploaded, %d skipped, %d failed)     ",
                i, total_photos, saved, skipped, failed))
    flush.console()
    
    # Skip if already exists in SharePoint
    if (check_sharepoint_file_exists(filename, folder_path, drive_id, token)) {
      skipped <- skipped + 1
      next
    }
    
    tryCatch({
      tmp  <- tempfile(fileext = ".jpg", tmpdir = tempdir())
      resp <- GET(row$photo_url, write_disk(tmp, overwrite = TRUE))
      
      if (status_code(resp) == 200) {
        file_content <- readBin(tmp, "raw", file.size(tmp))
        upload_to_sharepoint(file_content, filename, folder_path, drive_id, token)
        saved <- saved + 1
      } else {
        cat("\n")
        warning("Failed (HTTP ", status_code(resp), "): ", filename)
        failed <- failed + 1
      }
      file.remove(tmp)
    }, error = function(e) {
      cat("\n")
      warning("Error uploading ", filename, ": ", e$message)
      failed <<- failed + 1
    })
  }
  
  cat(sprintf("\n  Done! %d uploaded, %d skipped, %d failed\n", saved, skipped, failed))
}

# ── Wildnote Pull ─────────────────────────────────────────────────────────────

pull_project <- function(proj, projects, sp_token) {
  
  message("\n--- Processing project: ", proj$project_code, " ---")
  
  # Resolve project_id
  project_id <- projects %>%
    filter(project_code == proj$project_code) %>%
    { if (!is.null(proj$project_name)) filter(., project_name == proj$project_name) else . } %>%
    pull(project_id)
  
  if (length(project_id) != 1) {
    warning("Expected 1 project match for ", proj$project_code, " but found ", length(project_id), " — skipping.")
    return(NULL)
  }
  message("Found project_id: ", project_id)
  
  # Get SharePoint drive ID for this project
  drive_id <- get_sharepoint_drive_id(proj$sharepoint_site, sp_token)
  if (is.null(drive_id)) return(NULL)
  message("Found SharePoint drive_id: ", drive_id)
  
  # Pull survey forms
  survey_forms_response <- GET(
    url = paste0(base_url, "/projects/", project_id, "/survey_templates"),
    add_headers("X-API-Key" = api_key)
  )
  stop_for_status(survey_forms_response)
  survey_forms <- fromJSON(content(survey_forms_response, as = "text", encoding = "UTF-8"))$survey_templates
  
  # Print available forms
  message("Available forms:")
  for (form in unique(survey_forms$survey_template_name)) {
    message("  - ", form)
  }
  
  # Iterate through each form in config
  form_results <- lapply(proj$forms, function(form_config) {
    
    message("\n  Processing form: ", form_config$form_name)
    
    template_id <- survey_forms %>%
      filter(survey_template_name == form_config$form_name) %>%
      pull(survey_template_id)
    
    if (length(template_id) == 0) {
      warning("Form '", form_config$form_name, "' not found — skipping.")
      return(NULL)
    }
    message("  Found template_id: ", template_id)
    
    # Get total pages
    first_response <- GET(
      url   = paste0(base_url, "/projects/", project_id, "/survey_templates/", template_id),
      query = list(page = 1, per_page = 25),
      add_headers("X-API-Key" = api_key)
    )
    stop_for_status(first_response)
    first_data  <- fromJSON(content(first_response, as = "text", encoding = "UTF-8"))
    total_pages <- first_data$pagination$total_pages
    message("  Total pages: ", total_pages)
    
    # Pull all pages
    all_features <- lapply(1:total_pages, function(page) {
      resp <- GET(
        url   = paste0(base_url, "/projects/", project_id, "/survey_templates/", template_id),
        query = list(page = page, per_page = 25),
        add_headers("X-API-Key" = api_key)
      )
      stop_for_status(resp)
      data <- fromJSON(content(resp, as = "text", encoding = "UTF-8"))
      list(
        surveys = data$surveys$`Survey-Point`$features,
        photos  = data$surveys$Photos$features
      )
    })
    
    # Flatten surveys
    features   <- bind_rows(lapply(all_features, `[[`, "surveys"))
    surveys_df <- features$properties %>%
      mutate(
        longitude  = sapply(features$geometry$coordinates, function(x) if (!is.logical(x) && !is.na(x[1])) x[1] else NA_real_),
        latitude   = sapply(features$geometry$coordinates, function(x) if (!is.logical(x) && !is.na(x[2])) x[2] else NA_real_),
        created_at = as.POSIXct(created_at, format = "%Y-%m-%d %H:%M:%S"),
        updated_at = as.POSIXct(updated_at, format = "%Y-%m-%d %H:%M:%S"),
        date       = as.Date(date)
      ) %>%
      select(-survey_status) %>%
      arrange(date) %>%
      # no need for visit type for Bellevue
      #filter(is.na(visit_type) | visit_type != "") %>%
      filter(is.null(proj$start_date) | is.na(date) | date >= as.Date(proj$start_date))
    
    # Flatten photos
    if(length(all_features$photos)>0){
    photos_df <- bind_rows(lapply(all_features, `[[`, "photos")) %>%
      .$properties %>%
      mutate(
        created_at = as.POSIXct(created_at, format = "%Y-%m-%d %H:%M:%S"),
        updated_at = as.POSIXct(updated_at, format = "%Y-%m-%d %H:%M:%S"),
        date       = as.Date(date)
      ) %>%
      filter(is.null(proj$start_date) | is.na(date) | date >= as.Date(proj$start_date))
    } else {photos_df=data.frame()}
    safe_form_name <- gsub("[^a-zA-Z0-9_-]", "_", form_config$form_name)
    sp_folder      <- paste0(proj$sharepoint_folder, "/", safe_form_name)
    
    # Upload surveys CSV to SharePoint
    upload_csv_to_sharepoint(
      df          = surveys_df,
      filename    = paste0(proj$project_code, "_", safe_form_name, ".csv"),
      folder_path = sp_folder,
      drive_id    = drive_id,
      token       = sp_token
    )
    
    # Upload photos metadata CSV to SharePoint
    upload_csv_to_sharepoint(
      df          = photos_df,
      filename    = paste0(proj$project_code, "_", safe_form_name, "_photos.csv"),
      folder_path = sp_folder,
      drive_id    = drive_id,
      token       = sp_token
    )
    
    # Upload photos to SharePoint
    message("  Uploading photos to SharePoint...")
    upload_photos_to_sharepoint(photos_df, proj, form_config$form_name, drive_id, sp_token)
    
    return(list(surveys = surveys_df, photos = photos_df))
  })
  
  names(form_results) <- sapply(proj$forms, `[[`, "form_name")
  return(form_results)
}

# ── Run ───────────────────────────────────────────────────────────────────────

# Pull all projects once
projects_response <- GET(
  url = paste0(base_url, "/projects"),
  add_headers("X-API-Key" = api_key)
)
stop_for_status(projects_response)
projects <- fromJSON(content(projects_response, as = "text", encoding = "UTF-8"))$projects

# Authenticate with SharePoint once
message("Authenticating with SharePoint...")
sp_token <- get_sharepoint_token()

# Iterate through all projects in config
results <- lapply(config$projects, pull_project, projects = projects, sp_token = sp_token)
names(results) <- sapply(config$projects, `[[`, "project_code")

message("\n✓ All projects processed successfully.")
