"""
analyze_apim_performance — AI-driven performance analysis
===========================================================
Timer-triggered function that runs a two-phase AI loop:

  Phase 1 — Broad telemetry collection
    Query all relevant Application Insights tables (requests, dependencies,
    exceptions, traces, customMetrics) using the App Insights resource endpoint
    so classic table names always resolve regardless of workspace alias state.

  Phase 2 — AI-driven query selection
    The AI reviews the raw samples and returns up to 5 targeted KQL queries
    it considers most relevant for performance analysis (bottlenecks, latency
    hotspots, error patterns, anomalies).

  Phase 3 — Execute selected queries
    Run each AI-chosen KQL query against Log Analytics.

  Phase 4 — Final analysis
    Feed the query results back to the AI and ask for a structured performance
    analysis report with findings, root-cause hypotheses, and recommendations.

  Phase 5 — Persist
    Store the full report (analysis text + query metadata) to Azure Blob Storage
    under collected-data/analysis/<date>/.
"""
import json
import logging
import os
from datetime import datetime, timedelta, timezone
from typing import Any

import azure.functions as func
from azure.identity import ManagedIdentityCredential, get_bearer_token_provider
from azure.monitor.query import LogsQueryClient, LogsQueryStatus
from azure.storage.blob import BlobServiceClient
from openai import AzureOpenAI

# ---------------------------------------------------------------------------
# Module-level singletons — reused across warm invocations on the same worker
# ---------------------------------------------------------------------------
_credential  = ManagedIdentityCredential()
_logs_client = LogsQueryClient(_credential)


# ---------------------------------------------------------------------------
# Internal helpers
# ---------------------------------------------------------------------------

class _TableNotFoundError(Exception):
    """Raised by _run_query when the queried table doesn't exist in the workspace yet."""
    def __init__(self, table_name: str) -> None:
        self.table_name = table_name
        super().__init__(table_name)


def _is_table_not_found(exc: Exception) -> bool:
    """Return True if the exception is SEM0100 — the table doesn't exist in the workspace yet.

    azure-core's HttpResponseError nests the real error code two levels deep:
      exc.error (ODataV4Error)
        .innererror  -> {"code": "SemanticError", "innererror": {"code": "SEM0100", ...}}
    Walking the chain is more reliable than string-matching repr(exc).
    """
    try:
        inner = getattr(getattr(exc, 'error', None), 'innererror', None) or {}
        while inner:
            if inner.get('code') == 'SEM0100':
                return True
            inner = inner.get('innererror') or {}
    except Exception:
        pass
    # Fallback: some SDK versions may format differently
    return 'SEM0100' in repr(exc)


def _run_query(resource_id: str, kql: str, timespan: timedelta) -> list[dict[str, Any]]:
    """Execute a KQL query against an App Insights resource and return rows as
    a list of column-keyed dicts.

    Uses query_resource() with the App Insights resource ID so that classic
    table names (requests, dependencies, exceptions, traces, customMetrics)
    always resolve correctly via the AI endpoint rather than the LA workspace.

    Raises _TableNotFoundError (SEM0100) when the table doesn't exist yet.
    Returns an empty list for any other failure so callers treat missing data
    as a non-fatal condition.
    """
    try:
        result = _logs_client.query_resource(
            resource_id=resource_id,
            query=kql,
            timespan=timespan,
        )
        if result.status != LogsQueryStatus.SUCCESS or not result.tables:
            return []
        table   = result.tables[0]
        # azure-monitor-query 2.x returns columns as List[str]; 1.x returned LogsTableColumn objects
        columns = [col.name if hasattr(col, 'name') else col for col in table.columns]
        return [dict(zip(columns, row)) for row in table.rows]
    except Exception as exc:
        if _is_table_not_found(exc):
            raise _TableNotFoundError(kql.split('|')[0].strip().split()[0]) from exc
        logging.warning(f'KQL query failed — {exc}\nQuery (first 200 chars): {kql[:200]}')
        return []


def _compact_rows(rows: list[dict[str, Any]], max_rows: int = 40, max_str_len: int = 300) -> list[dict[str, Any]]:
    """Truncate to max_rows and cap long string values to keep prompt sizes manageable."""
    out = []
    for row in rows[:max_rows]:
        clean: dict[str, Any] = {}
        for k, v in row.items():
            if v is None:
                continue
            if isinstance(v, str) and len(v) > max_str_len:
                v = v[:max_str_len] + '…'
            clean[k] = v
        out.append(clean)
    return out


def _build_openai_client() -> tuple[AzureOpenAI, str]:
    """Construct an AzureOpenAI client using a managed-identity token provider.

    azure_ad_token_provider is a callable invoked per-request so the SDK always
    uses a fresh, non-expired token — the recommended pattern for managed identity
    with the openai Python SDK v1.x.
    """
    token_provider = get_bearer_token_provider(
        _credential, 'https://cognitiveservices.azure.com/.default'
    )
    client = AzureOpenAI(
        azure_endpoint=os.environ['AZURE_OPENAI_ENDPOINT'],
        azure_ad_token_provider=token_provider,
        api_version='2024-02-01',
    )
    deployment = os.environ.get('AZURE_OPENAI_DEPLOYMENT', 'gpt-4o-mini')
    return client, deployment


def _select_queries(
    client: AzureOpenAI,
    deployment: str,
    samples: dict[str, list[dict[str, Any]]],
) -> list[dict[str, str]]:
    """Phase 1 AI call — given raw telemetry samples, ask the AI to choose
    up to 5 targeted KQL queries that best surface performance issues.

    Returns a list of {"label": ..., "kql": ...} dicts.
    An empty list is returned if the AI response cannot be parsed.
    """
    system_prompt = (
        'You are an expert in Azure Application Insights, KQL, and API performance analysis. '
        'You will receive JSON samples of raw telemetry from multiple Application Insights tables '
        'collected over the last hour from an Azure API Management system. '
        'Your task is to identify which signals are most relevant for performance analysis and '
        'return up to 5 targeted KQL queries that would best surface bottlenecks, latency hotspots, '
        'error patterns, anomalies, or unusual behaviour. '
        'The queries will be executed against the same Log Analytics workspace. '
        'Respond ONLY with a valid JSON object — no markdown, no extra text — matching this schema:\n'
        '{'
        '"rationale": "<brief explanation of which tables/fields you chose and why>",'
        '"selected_queries": [{"label": "<short descriptive label>", "kql": "<valid KQL query>"}]'
        '}'
    )
    user_prompt = (
        'Here are the raw telemetry samples from the last hour:\n\n'
        + json.dumps(samples, default=str, separators=(',', ':'))
    )

    try:
        response = client.chat.completions.create(
            model=deployment,
            messages=[
                {'role': 'system', 'content': system_prompt},
                {'role': 'user',   'content': user_prompt},
            ],
            response_format={'type': 'json_object'},
            max_tokens=1500,
        )
    except Exception as exc:
        logging.error(f'OpenAI query-selection call failed: {type(exc).__name__}: {exc}')
        return []

    raw = response.choices[0].message.content
    try:
        parsed    = json.loads(raw)
        rationale = parsed.get('rationale', '')
        logging.info(f'AI query-selection rationale: {rationale}')
        queries   = parsed.get('selected_queries', [])
        return [q for q in queries if isinstance(q, dict) and 'kql' in q and 'label' in q]
    except (json.JSONDecodeError, KeyError) as exc:
        logging.error(f'Failed to parse AI query-selection response: {exc}\nRaw response: {raw}')
        return []


def _analyse_results(
    client: AzureOpenAI,
    deployment: str,
    query_results: list[dict[str, Any]],
) -> str:
    """Phase 2 AI call — given the results of the selected queries, produce
    a structured performance analysis report with implementation-level suggestions.
    """
    system_prompt = (
        'You are an expert in Azure integration architecture and API performance analysis.\n\n'
        'SYSTEM ARCHITECTURE:\n'
        'The system being analysed is a data-collection pipeline built on Azure:\n'
        '  - Azure API Management (APIM): entry point; routes requests to backends\n'
        '  - Logic App Standard ("collect-and-transform" workflow):\n'
        '      Step 1 — receives an HTTP POST {source, payload}\n'
        '      Step 2 — POSTs the payload to the Function App /api/transform endpoint\n'
        '      Step 3 — returns the enriched response or a structured error\n'
        '  - Azure Function App (Python 3.11, Consumption Y1):\n'
        '      /api/transform — validates, normalises keys, enriches and writes to blob\n'
        '      analyze_apim_performance — timer-triggered (hourly), runs this analysis\n'
        '  - Azure Blob Storage: persists collected data and analysis reports\n'
        '  - Azure Application Insights: telemetry for all of the above\n\n'
        'YOUR TASK:\n'
        'Produce a structured report with FIVE sections:\n'
        '  1. Key findings and hotspots (quantitative, cite durations / counts from data)\n'
        '  2. Error patterns and their likely root causes\n'
        '  3. Latency breakdown (p50 / p95 estimates where data allows)\n'
        '  4. Implementation-specific improvement suggestions — focus on:\n'
        '       * Steps in the Logic App workflow that could be combined or eliminated\n'
        '       * Operations that could run in parallel instead of sequentially\n'
        '       * Function App cold-start / Consumption plan impact and mitigation\n'
        '       * APIM policy optimisations (caching, retry, timeout policies)\n'
        '       * Blob write patterns (batch vs per-request)\n'
        '       * Any other architecture-level change that would reduce end-to-end latency\n'
        '  5. Prioritised action list (high / medium / low impact, with effort estimate)\n\n'
        'Be factual and quantitative wherever the data supports it. '
        'Reference specific operation names, durations and row counts from the query results.'
    )
    user_prompt = (
        'Query results from Application Insights:\n\n'
        + json.dumps(query_results, default=str, separators=(',', ':'))
    )

    try:
        response = client.chat.completions.create(
            model=deployment,
            messages=[
                {'role': 'system', 'content': system_prompt},
                {'role': 'user',   'content': user_prompt},
            ],
            max_tokens=2500,
        )
        return response.choices[0].message.content.strip()
    except Exception as exc:
        logging.error(f'OpenAI analysis call failed: {type(exc).__name__}: {exc}')
        return f'Analysis failed: {exc}'


def _store_report(report: str, metadata: dict[str, Any]) -> str:
    """Persist the analysis report to Azure Blob Storage under
    collected-data/analysis/<YYYY/MM/DD>/apim-analysis-<HH-MM-SS>.json.

    Returns the blob path on success, empty string on failure or
    when storage is not configured.
    """
    storage_url = os.environ.get('STORAGE_ACCOUNT_URL', '')
    if not storage_url:
        logging.warning('STORAGE_ACCOUNT_URL not set — skipping report storage')
        return ''
    try:
        now       = datetime.now(timezone.utc)
        blob_name = f"{now.strftime('%Y/%m/%d')}/apim-analysis-{now.strftime('%H-%M-%S')}.json"
        content   = json.dumps({'report': report, **metadata}, indent=2)
        (
            BlobServiceClient(account_url=storage_url, credential=_credential)
            .get_container_client('analysis')
            .upload_blob(name=blob_name, data=content, overwrite=True)
        )
        logging.info(f'Analysis report stored: {blob_name}')
        return blob_name
    except Exception as exc:
        logging.error(f'Failed to store analysis report: {exc}')
        return ''


# ---------------------------------------------------------------------------
# Entry point
# ---------------------------------------------------------------------------

def main(mytimer: func.TimerRequest) -> None:
    logging.info('APIM performance analysis triggered')

    # App Insights resource ID — used with query_resource() so classic table
    # names (requests, dependencies, …) always resolve via the AI endpoint.
    appinsights_resource_id = os.environ['APP_INSIGHTS_RESOURCE_ID']
    timespan     = timedelta(hours=1)

    # ------------------------------------------------------------------
    # Step 1 — Broad collection: query all relevant tables with no filters
    # so the AI can see everything that is available for the past hour.
    # ------------------------------------------------------------------
    broad_queries: dict[str, str] = {
        'requests': (
            'requests'
            '| where timestamp > ago(1h)'
            '| order by timestamp desc'
            '| take 20'
            '| project timestamp, name, url, duration, resultCode, success, operation_Id, cloud_RoleName'
        ),
        'dependencies': (
            'dependencies'
            '| where timestamp > ago(1h)'
            '| order by timestamp desc'
            '| take 20'
            '| project timestamp, name, target, type, duration, resultCode, success, operation_Id'
        ),
        'exceptions': (
            'exceptions'
            '| where timestamp > ago(1h)'
            '| order by timestamp desc'
            '| take 15'
            '| project timestamp, type, outerMessage, severityLevel, operation_Id'
        ),
        'traces': (
            'traces'
            '| where timestamp > ago(1h)'
            '| where cloud_RoleName != \'paai-func-dev\''
            '| order by timestamp desc'
            '| take 15'
            '| project timestamp, message, severityLevel, operation_Id'
        ),
        'customMetrics': (
            'customMetrics'
            '| where timestamp > ago(1h)'
            '| order by timestamp desc'
            '| take 15'
            '| project timestamp, name, value, operation_Id'
        ),
    }

    logging.info('--- Phase 1: broad telemetry collection ---')
    logging.info(f'Querying App Insights resource for tables: {list(broad_queries.keys())} over the last hour')

    samples: dict[str, list[dict[str, Any]]] = {}
    tables_not_found: list[str] = []
    for table_name, kql in broad_queries.items():
        try:
            rows = _run_query(appinsights_resource_id, kql, timespan)
        except _TableNotFoundError as e:
            logging.info(f'  [{table_name}] not yet available in this workspace (no data has flowed to this table)')
            tables_not_found.append(e.table_name)
            continue
        if rows:
            samples[table_name] = _compact_rows(rows, max_rows=15, max_str_len=150)
            logging.info(f'  [{table_name}] {len(rows)} row(s) collected')
        else:
            logging.info(f'  [{table_name}] table exists but no data in the last hour')

    total_rows = sum(len(v) for v in samples.values())
    logging.info(
        f'Broad collection complete: {len(samples)}/{len(broad_queries)} tables with data, '
        f'{total_rows} total rows'
        + (f' ({len(tables_not_found)} table(s) not yet initialised: {tables_not_found})' if tables_not_found else '')
    )

    if not samples:
        if len(tables_not_found) == len(broad_queries):
            logging.info(
                'No App Insights tables exist yet in this workspace. '
                'Send some requests through APIM to populate telemetry, then wait a few minutes.'
            )
        else:
            logging.info('All known tables are empty for the past hour — no APIM traffic to analyse')
        return

    # ------------------------------------------------------------------
    # Step 2 — AI selects the most relevant KQL queries
    # ------------------------------------------------------------------
    logging.info('--- Phase 2: AI-driven query selection ---')
    openai_client, deployment = _build_openai_client()
    logging.info(f'Sending telemetry samples to {deployment} for query selection...')

    selected_queries = _select_queries(openai_client, deployment, samples)
    if not selected_queries:
        logging.warning('AI returned no queries — skipping analysis')
        return

    logging.info(f'AI selected {len(selected_queries)} quer(ies):')
    for i, q in enumerate(selected_queries, 1):
        logging.info(f'  {i}. {q["label"]}')

    # ------------------------------------------------------------------
    # Step 3 — Execute the selected queries
    # ------------------------------------------------------------------
    logging.info('--- Phase 3: executing selected queries ---')
    query_results: list[dict[str, Any]] = []
    for i, q in enumerate(selected_queries, 1):
        logging.info(f'  [{i}/{len(selected_queries)}] Running: {q["label"]}')
        rows = _run_query(appinsights_resource_id, q['kql'], timespan)
        query_results.append({
            'label':     q['label'],
            'kql':       q['kql'],
            'row_count': len(rows),
            'rows':      _compact_rows(rows, max_rows=50),
        })
        logging.info(f'         → {len(rows)} row(s) returned')

    # ------------------------------------------------------------------
    # Step 4 — Final AI analysis of the targeted data
    # ------------------------------------------------------------------
    logging.info('--- Phase 4: final performance analysis ---')
    logging.info(f'Sending {len(query_results)} query result(s) to {deployment} for analysis...')
    report = _analyse_results(openai_client, deployment, query_results)
    preview = report[:500] + ('…' if len(report) > 500 else '')
    logging.info(f'Report preview ({len(report)} chars):\n{preview}')

    # ------------------------------------------------------------------
    # Step 5 — Persist the report to blob storage
    # ------------------------------------------------------------------
    logging.info('--- Phase 5: persisting report ---')
    blob_path = _store_report(report, {
        'generatedAt':     datetime.now(timezone.utc).isoformat(),
        'timespanHours':   1,
        'tablesQueried':   list(samples.keys()),
        'selectedQueries': [{'label': q['label'], 'kql': q['kql']} for q in selected_queries],
    })
    if blob_path:
        logging.info(f'=== Analysis complete — report saved to: {blob_path} ===')
    else:
        logging.info('=== Analysis complete — report not persisted (no storage configured) ===')


