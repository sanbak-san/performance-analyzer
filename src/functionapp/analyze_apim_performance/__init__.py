import logging
import os
from datetime import timedelta

import azure.functions as func
from azure.identity import ManagedIdentityCredential
from azure.monitor.query import LogsQueryClient, LogsQueryStatus
from openai import AzureOpenAI

# Module-level singletons — reused across invocations on the same worker instance
_credential  = ManagedIdentityCredential()
_logs_client = LogsQueryClient(_credential)


def main(mytimer: func.TimerRequest) -> None:
    logging.info('APIM performance analysis triggered')

    workspace_id = os.environ['LOG_ANALYTICS_WORKSPACE_ID']
    timespan      = timedelta(hours=1)

    # Step 1: fetch recent APIM requests with their distributed trace IDs
    apim_query = """
    requests
    | where cloud_RoleName == 'apim' and timestamp > ago(1h)
    | project operation_Id, name, url, duration, resultCode, success, timestamp
    | order by timestamp desc
    | take 20
    """

    apim_response = _logs_client.query_workspace(
        workspace_id=workspace_id,
        query=apim_query,
        timespan=timespan
    )

    if apim_response.status != LogsQueryStatus.SUCCESS:
        logging.error(f'APIM query failed: {apim_response.status}')
        return

    rows = apim_response.tables[0].rows
    if not rows:
        logging.info('No APIM requests in the past hour — nothing to analyse')
        return

    # Step 2: batch-fetch all traces in a single query (avoids N+1 round-trips)
    operation_ids = [row[0] for row in rows]
    # Sanitise each ID — operation_Id is a hex string; reject anything unexpected
    safe_ids = [oid for oid in operation_ids if str(oid).replace('-', '').isalnum()]
    if not safe_ids:
        logging.warning('No valid operation IDs found after sanitisation')
        return

    ids_literal = ', '.join(f"'{oid}'" for oid in safe_ids)
    trace_query = f"""
    let target_ids = dynamic([{ids_literal}]);
    union requests, dependencies
    | where operation_Id in (target_ids)
    | project operation_Id, itemType, name, target, duration, resultCode, success, timestamp
    | order by operation_Id asc, timestamp asc
    """

    trace_response = _logs_client.query_workspace(
        workspace_id=workspace_id,
        query=trace_query,
        timespan=timespan
    )

    if trace_response.status != LogsQueryStatus.SUCCESS:
        logging.error(f'Trace query failed: {trace_response.status}')
        return

    # Group trace rows by operation_Id
    traces: dict[str, list[str]] = {}
    for row in trace_response.tables[0].rows:
        oid = str(row[0])
        traces.setdefault(oid, []).append(str(row[1:]))

    if not traces:
        logging.info('No trace data returned for the collected operation IDs')
        return

    # Step 3: build the OpenAI client once per invocation (refreshes the managed identity token)
    openai_token = _credential.get_token('https://cognitiveservices.azure.com/.default').token
    openai_client = AzureOpenAI(
        azure_endpoint=os.environ['AZURE_OPENAI_ENDPOINT'],
        azure_ad_token=openai_token,
        api_version='2024-02-01',
    )
    openai_deployment = os.environ.get('AZURE_OPENAI_DEPLOYMENT', 'gpt-35-turbo')

    # Step 4: analyse each trace with OpenAI
    for oid, steps in traces.items():
        try:
            prompt = (
                'You are an expert in distributed tracing and API performance. '
                'Given the following trace steps, summarise any performance issues, '
                'bottlenecks, or patterns. Suggest possible root causes and improvements.'
                '\n\nTrace steps:\n' + '\n'.join(steps)
            )
            response = openai_client.chat.completions.create(
                model=openai_deployment,
                messages=[
                    {'role': 'system', 'content': 'You are an API performance expert.'},
                    {'role': 'user', 'content': prompt},
                ],
                max_tokens=400,
            )
            ai_summary = response.choices[0].message.content
            logging.info(f'[{oid}] {ai_summary}')
        except Exception as exc:
            logging.error(f'AI analysis failed for operation {oid}: {exc}')

