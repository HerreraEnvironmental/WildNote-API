
library(httr)
library(jsonlite)
library(dplyr)
library(lubridate)
library(tidyr)

# ── Wildnote Pull ─────────────────────────────────────────────────────────────

pull_project_WQ <- function(proj_code,proj_name,proj_form,start_date,end_date) {


# Pull all projects once to get related IDs
projects_response <- GET(
  url = paste0(base_url, "/projects"),
  add_headers("X-API-Key" = api_key)
)
stop_for_status(projects_response)
projects <- fromJSON(content(projects_response, as = "text", encoding = "UTF-8"))$projects

  message("\n--- Processing project: ", proj_name, " ---")
  
  # Resolve project_id
  project_id <- projects %>%
    filter(project_code ==proj_code) %>%
    { if (!is.null(proj_name)) filter(., project_name == proj_name) else . } %>%
    pull(project_id)
  
  if (length(project_id) != 1) {
    warning("Expected 1 project match for ", proj_code, " but found ", length(project_id), " — skipping.")
    return(NULL)
  }
  message("Found project_id: ", project_id)
  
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
    
    template_id <- survey_forms %>%
      filter(survey_template_name == proj_form) %>%
      pull(survey_template_id)
    
    if (length(template_id) == 0) {
      warning("Form '", proj_form, "' not found — skipping.")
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
        surveys = data$surveys$site$features
      )
    })
    
    # Flatten surveys
    features   <- bind_rows(all_features)
    surveys_df <- features$surveys$properties %>%
      mutate(
        created_at = lubridate::as_datetime(created_at, format = "%Y-%m-%d %H:%M:%S"),
        updated_at = lubridate::as_datetime(updated_at, format = "%Y-%m-%d %H:%M:%S"),
        date       = lubridate::as_date(date),
        datetime   = lubridate::as_datetime(paste(date,collection_time),format = "%Y-%m-%d %H:%M %p")
      ) %>%
      select(-c(user,user_id,repeater_observation_id,staff_gauge_height:label)) %>%
      arrange(date) %>%
      filter( date >= as.Date(start_date)&date<=as.Date(end_date)) %>%
      tidyr::pivot_longer(!c(survey_id,created_at,updated_at,location,date,collection_time,datetime),names_to='FieldParm',values_to='result')
    
    return(surveys_df)
  
}


