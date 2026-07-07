import os
import io
import yaml
from dotenv import load_dotenv
from azure.storage.blob import BlobServiceClient
from azure.identity import ClientSecretCredential
from office365.sharepoint.client_context import ClientContext
from office365.runtime.auth.client_credential import ClientCredential
from office365.runtime.auth.user_credential import UserCredential

def get_sharepoint_context(site_url):
    credentials = UserCredential(
        os.getenv("SHAREPOINT_USERNAME"),  # your herrerainc email
        os.getenv("SHAREPOINT_PASSWORD")
    )
    return ClientContext(site_url).with_credentials(credentials)

load_dotenv()

# Load config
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
        account_url = f"https://{os.getenv('AZURE_STORAGE_ACCOUNT')}.blob.core.windows.net",
        credential  = credential
    )
    return client.get_container_client(os.getenv("AZURE_STORAGE_CONTAINER"))

# ── SharePoint ────────────────────────────────────────────────────────────────

def get_sharepoint_context(site_url):
    credentials = ClientCredential(
        os.getenv("AZURE_CLIENT_ID"),
        os.getenv("AZURE_CLIENT_SECRET")
    )
    return ClientContext(site_url).with_credentials(credentials)

def ensure_sharepoint_folder(ctx, folder_path):
    """Create folder in SharePoint if it doesn't exist."""
    try:
        folder = ctx.web.ensure_folder_path(folder_path).execute_query()
        return folder
    except Exception as e:
        print(f"  Error ensuring folder {folder_path}: {e}")
        return None

def upload_to_sharepoint(ctx, file_content, folder_path, filename):
    try:
        folder = ctx.web.ensure_folder_path(folder_path).execute_query()
        folder.upload_file(filename, file_content).execute_query()
        print(f"  Uploaded to SharePoint: {folder_path}/{filename}")
    except Exception as e:
        print(f"  Error uploading {filename}: {e}")

# ── Sync ──────────────────────────────────────────────────────────────────────

def sync_project(proj, container):
    project_code     = proj["project_code"]
    sharepoint_site  = proj["sharepoint_site"]
    sharepoint_base  = proj["sharepoint_folder"]

    print(f"\n--- Syncing project: {project_code} ---")

    ctx = get_sharepoint_context(sharepoint_site)

    # List all blobs for this project
    blobs = container.list_blobs(name_starts_with=f"{project_code}/")

    for blob in blobs:
        blob_name = blob.name

        # Build SharePoint folder path mirroring blob structure
        # Strip project_code prefix and filename to get subfolder
        relative_path = blob_name[len(project_code) + 1:]  # e.g. Sampling_Field_Form_1_0/file.csv
        parts         = relative_path.split("/")
        filename      = parts[-1]
        subfolder     = "/".join(parts[:-1])  # everything except filename

        sharepoint_folder = f"{sharepoint_base}/{project_code}/{subfolder}"

        print(f"\r  Syncing: {blob_name}", end="")

        # Download blob content
        try:
            blob_client   = container.get_blob_client(blob_name)
            blob_content  = blob_client.download_blob().readall()
            upload_to_sharepoint(ctx, blob_content, sharepoint_folder, filename)
        except Exception as e:
            print(f"\n  Error downloading blob {blob_name}: {e}")

    print(f"\n  Done syncing {project_code}")

# ── Run ───────────────────────────────────────────────────────────────────────

container = get_blob_container()

for proj in config["projects"]:
    sync_project(proj, container)

print("\n✓ All projects synced to SharePoint.")
