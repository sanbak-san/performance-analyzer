import json
import logging
import os
from datetime import datetime, timezone

import azure.functions as func
from azure.identity import ManagedIdentityCredential
from azure.storage.blob import BlobServiceClient

REQUIRED_FIELDS = ['source', 'payload']
STORAGE_ACCOUNT_URL = os.environ.get('STORAGE_ACCOUNT_URL', '')
CONTAINER_NAME = 'collected-data'

# Module-level singletons — reused across invocations on the same worker instance
_credential          = ManagedIdentityCredential()
_blob_service_client = (
    BlobServiceClient(account_url=STORAGE_ACCOUNT_URL, credential=_credential)
    if STORAGE_ACCOUNT_URL else None
)


def _validate(body: dict) -> list:
    """Return list of missing required fields."""
    return [f for f in REQUIRED_FIELDS if f not in body]


def _normalize_keys(d: dict) -> dict:
    """Recursively normalize dict keys to snake_case and strip string values."""
    result = {}
    for k, v in d.items():
        normalized_key = k.strip().lower().replace('-', '_').replace(' ', '_')
        if isinstance(v, dict):
            result[normalized_key] = _normalize_keys(v)
        elif isinstance(v, str):
            result[normalized_key] = v.strip()
        else:
            result[normalized_key] = v
    return result


def _enrich(body: dict) -> dict:
    """Enrich the payload with metadata."""
    return {
        'source': body['source'],
        'payload': _normalize_keys(body['payload']),
        'processedAt': datetime.now(timezone.utc).isoformat(),
        'version': '1.0',
        'status': 'processed',
    }


def _store_to_blob(data: dict) -> str:
    """Persist the enriched data to Azure Blob Storage using managed identity.

    Returns the blob path on success, or an empty string if storage is unavailable.
    """
    if _blob_service_client is None:
        logging.warning('STORAGE_ACCOUNT_URL is not configured; skipping blob storage.')
        return ''

    try:
        container_client = _blob_service_client.get_container_client(CONTAINER_NAME)

        date_prefix = datetime.now(timezone.utc).strftime('%Y/%m/%d')
        # Replace colons in the ISO timestamp so the path is safe on all platforms
        safe_ts   = data['processedAt'].replace(':', '-')
        blob_name = f"{date_prefix}/{data['source']}/{safe_ts}.json"

        container_client.upload_blob(
            name=blob_name,
            data=json.dumps(data, indent=2),
            overwrite=True
        )
        logging.info(f"Stored result to blob: {blob_name}")
        return blob_name
    except Exception as exc:
        logging.error(f"Failed to store result in blob storage: {exc}")
        return ''


def main(req: func.HttpRequest) -> func.HttpResponse:
    logging.info('Transform function triggered')

    # Parse request body
    try:
        body = req.get_json()
    except ValueError:
        return func.HttpResponse(
            json.dumps({'error': 'Request body must be valid JSON'}),
            mimetype='application/json',
            status_code=400
        )

    # Validate required fields
    missing = _validate(body)
    if missing:
        return func.HttpResponse(
            json.dumps({'error': f"Missing required fields: {missing}"}),
            mimetype='application/json',
            status_code=422
        )

    # Enrich and persist
    enriched = _enrich(body)
    blob_path = _store_to_blob(enriched)
    if blob_path:
        enriched['blobPath'] = blob_path

    return func.HttpResponse(
        json.dumps(enriched),
        mimetype='application/json',
        status_code=200
    )
