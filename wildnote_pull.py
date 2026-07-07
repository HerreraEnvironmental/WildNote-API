import os
import io
import requests
import pandas as pd
import yaml
from datetime import datetime
from dotenv import load_dotenv
from azure.storage.blob import BlobServiceClient
from azure.identity import ClientSecretCredential

load_dotenv()

API_KEY  = os.getenv("WILDNOTE_API_KEY")
BASE_URL = "https://web.wildnoteapp.com/api/developer/v1"
HEADERS  = {"X-API-Key": API_KEY}

# ── Config ────────────────────────────────────────────────────────────────────

with open("config.yaml", "r") as f:
    config = yaml.safe_load(f)

# ── Azure Blob ────────────────────────────────────────────────────────────────

def get_blob_container():
    credential = ClientSecretCredential(
        tenant_id     = os.getenv("AZURE_TENANT_ID"),
        client_id     = os.getenv("AZURE_CLIENT_ID"),
        client_secret = os.getenv("AZURE_CLIENT_SECRET")
    )
    client = BlobServiceClient(
        account_url  = f"https://{os.getenv('AZURE_STORAGE_ACCOUNT')}.blob.core.windows.net",
        credential   = credential
    )
    return client.get_container_client(os.getenv("AZURE_STORAGE_CONTAINER"))

def upload_csv_to_blob(df, blob_path, container):
    buffer = io.StringIO()
    df.to_csv(buffer, index=False)
    buffer.seek(0)
    container.upload_blob(
        name=blob_path,
        data=buffer.getvalue().encode("utf-8"),
        overwrite=True
    )
    print(f"  Uploaded to blob: {blob_path}")

def upload_photos_to_blob(photos_df, project_code, form_name, container):
    safe_form_name   = "".join(c if c.isalnum() or c in "-_" else "_" for c in form_name)
    total_photos     = len(photos_df)
    saved = skipped = failed = 0
    caption_counters = {}

    for i, row in enumerate(photos_df.itertuples(), 1):
        survey_folder = f"{row.date}_{row.survey_id}"

        # Build caption
        caption = str(row.photo_caption).strip() if row.photo_caption else ""
        if not caption or caption == "nan":
            caption_counters[str(row.survey_id)] = caption_counters.get(str(row.survey_id), 0) + 1
            caption = f"photo_{caption_counters[str(row.survey_id)]}"
        else:
            caption = "".join(c if c.isalnum() or c in "-_" else "_" for c in caption)
            caption = caption[:15]

        filename  = f"{project_code}_{row.date}_{caption}.jpg"
        blob_path = f"{project_code}/photos/{safe_form_name}/{survey_folder}/{filename}"

        print(f"\r  {i} of {total_photos} photos processed ({saved} uploaded, {skipped} skipped, {failed} failed)", end="")

        # Skip if exists
        blob_client = container.get_blob_client(blob_path)
        if blob_client.exists():
            skipped += 1
            continue

        try:
            resp = requests.get(row.photo_url, stream=True)
            if resp.status_code == 200:
                container.upload_blob(name=blob_path, data=resp.content, overwrite=True)
                saved += 1
            else:
                print(f"\n  Failed (HTTP {resp.status_code}): {filename}")
                failed += 1
        except Exception as e:
            print(f"\n  Error uploading {filename}: {e}")
            failed += 1

    print(f"\n  Done! {saved} uploaded, {skipped} skipped, {failed} failed")

# ── Wildnote Helpers ──────────────────────────────────────────────────────────

def get_project_id(projects, project_code, project_name=None):
    filtered = projects[projects["project_code"] == project_code]
    if project_name:
        filtered = filtered[filtered["project_name"] == project_name]
    if len(filtered) != 1:
        print(f"  Expected 1 match for {project_code}, found {len(filtered)} — skipping.")
        return None
    return filtered.iloc[0]["project_id"]

def get_survey_forms(project_id):
    response = requests.get(f"{BASE_URL}/projects/{project_id}/survey_templates", headers=HEADERS)
    response.raise_for_status()
    forms = pd.DataFrame(response.json()["survey_templates"])
    print("  Available forms:")
    for form in forms["survey_template_name"].unique():
        print(f"    - {form}")
    return forms

def get_all_features(project_id, template_id, start_date=None):
    # Get total pages
    resp = requests.get(
        f"{BASE_URL}/projects/{project_id}/survey_templates/{template_id}",
        headers=HEADERS,
        params={"page": 1, "per_page": 25}
    )
    resp.raise_for_status()
    data        = resp.json()
    total_pages = data["pagination"]["total_pages"]
    print(f"  Total pages: {total_pages}")

    all_surveys = []
    all_photos  = []

    for page in range(1, total_pages + 1):
        resp = requests.get(
            f"{BASE_URL}/projects/{project_id}/survey_templates/{template_id}",
            headers=HEADERS,
            params={"page": page, "per_page": 25}
        )
        resp.raise_for_status()
        data = resp.json()

        # Surveys
        survey_features = data["surveys"]["Survey-Point"]["features"]
        for f in survey_features:
            row    = f["properties"]
            coords = f["geometry"].get("coordinates") if f.get("geometry") else None
            row["longitude"] = coords[0] if coords and len(coords) == 2 else None
            row["latitude"]  = coords[1] if coords and len(coords) == 2 else None
            all_surveys.append(row)

        # Photos
        photo_features = data["surveys"].get("Photos", {}).get("features", [])
        for f in photo_features:
            all_photos.append(f["properties"])

    # Build dataframes
    surveys_df = pd.DataFrame(all_surveys)
    surveys_df["date"]       = pd.to_datetime(surveys_df["date"]).dt.date
    surveys_df["created_at"] = pd.to_datetime(surveys_df["created_at"])
    surveys_df["updated_at"] = pd.to_datetime(surveys_df["updated_at"])
    surveys_df = surveys_df.drop(columns=["survey_status"], errors="ignore")
    surveys_df = surveys_df[surveys_df["visit_type"].notna() & (surveys_df["visit_type"] != "")]
    surveys_df = surveys_df.sort_values("date").reset_index(drop=True)

    photos_df = pd.DataFrame(all_photos)
    if not photos_df.empty:
        photos_df["date"]       = pd.to_datetime(photos_df["date"]).dt.date
        photos_df["created_at"] = pd.to_datetime(photos_df["created_at"])
        photos_df["updated_at"] = pd.to_datetime(photos_df["updated_at"])

    # Apply start_date filter
    if start_date:
        start      = datetime.strptime(str(start_date), "%Y-%m-%d").date()
        surveys_df = surveys_df[surveys_df["date"] >= start]
        if not photos_df.empty:
            photos_df = photos_df[photos_df["date"] >= start]

    return surveys_df, photos_df

# ── Main ──────────────────────────────────────────────────────────────────────

def pull_project(proj, projects, container):
    print(f"\n--- Processing project: {proj['project_code']} ---")

    project_id = get_project_id(projects, proj["project_code"], proj.get("project_name"))
    if not project_id:
        return None
    print(f"  Found project_id: {project_id}")

    survey_forms = get_survey_forms(project_id)

    results = {}
    for form_config in proj["forms"]:
        form_name = form_config["form_name"]
        print(f"\n  Processing form: {form_name}")

        match = survey_forms[survey_forms["survey_template_name"] == form_name]
        if match.empty:
            print(f"  Form '{form_name}' not found — skipping.")
            continue
        template_id = match.iloc[0]["survey_template_id"]
        print(f"  Found template_id: {template_id}")

        surveys_df, photos_df = get_all_features(
            project_id, template_id, proj.get("start_date")
        )

        safe_form_name = "".join(c if c.isalnum() or c in "-_" else "_" for c in form_name)

        # Upload surveys CSV
        upload_csv_to_blob(
            surveys_df,
            f"{proj['project_code']}/{safe_form_name}/{proj['project_code']}_{safe_form_name}.csv",
            container
        )

        # Upload photos metadata CSV
        if not photos_df.empty:
            upload_csv_to_blob(
                photos_df,
                f"{proj['project_code']}/{safe_form_name}/{proj['project_code']}_{safe_form_name}_photos.csv",
                container
            )

            # Upload photos to blob
            print(f"  Uploading photos to blob...")
            upload_photos_to_blob(photos_df, proj["project_code"], form_name, container)
        else:
            print("  No photos found for this form.")

        results[form_name] = {"surveys": surveys_df, "photos": photos_df}

    return results


# ── Run ───────────────────────────────────────────────────────────────────────

# Pull all projects once
response = requests.get(f"{BASE_URL}/projects", headers=HEADERS)
response.raise_for_status()
projects = pd.DataFrame(response.json()["projects"])

# Connect to blob once
container = get_blob_container()

# Iterate through all projects in config
all_results = {}
for proj in config["projects"]:
    all_results[proj["project_code"]] = pull_project(proj, projects, container)

print("\n✓ All projects processed successfully.")
