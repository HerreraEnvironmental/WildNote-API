
#run Wildnote Pull for WQ Data
source('getWildnoteWQdat.R')

readRenviron(".env")
api_key  <- Sys.getenv("WILDNOTE_API_KEY")
base_url <- "https://web.wildnoteapp.com/api/developer/v1"

# configure site info
wildnote_proj_code<-"19-07202-006"
wildnote_proj_name<-"City of Bellevue Utilities - Environmental Monitoring"
wildnote_form_name<-"Bellevue EMP - Routine Visit"

start_date<-'2026-07-01'
end_date<-'2026-07-30'

wildnoteWQout<-pull_project_WQ(
  proj_code = wildnote_proj_code,
  proj_name = wildnote_proj_name,
  proj_form = wildnote_form_name,
  start_date = start_date,
  end_date = end_date
)

wildnoteWQout %>%
  write.csv(paste0(Sys.Date(),'_',wildnote_form_name,'_',start_date,"_",end_date,'.csv'),row.names=F)