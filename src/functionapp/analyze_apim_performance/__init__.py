import logging
import os

import azure.functions as func
from azure.identity import ManagedIdentityCredential
from azure.monitor.query import LogsQueryClient
from openai import AzureOpenAI


def main(mytimer: func.TimerRequest) -> None:
    logging.info('APIM performance analysis triggered')

    credential = ManagedIdentityCredential()
    logs_client = LogsQueryClient(credential)
    workspace_id = os.environ['LOG_ANALYTICS_WORKSPACE_ID']

    # Step 1: fetch recent APIM requests together with their distributed trace ID
    apim_query = """
    requests
    | where cloud_RoleName == 'apim' and timestamp > ago(1h)
    | project operation_Id, name, url, duration, resultCode, success, timestamp
    | order by timestamp desc
    | take 20
    """

    apim_response = logs_client.query_workspace(
        workspace_id=workspace_id,
        query=apim_query,
        timespan=None
    )

    if apim_response.status != 'Success':
        logging.error(f'APIM query failed: {apim_response.status}')
        return

    rows = apim_response.tables[0].rows
    if not rows:
        logging.info('No APIM requests in the past hour — nothing to analyse')
        return

    # Step 2: build the OpenAI client once (reuses the same managed identity token)
    openai_token = credential.get_token('https://cognitiveservices.azure.com/.default').token
    openai_client = AzureOpenAI(
        azure_endpoint=os.environ['AZURE_OPENAI_ENDPOINT'],
        azure_ad_token=openai_token,
        api_version='2024-02-01',
    )
    openai_deployment = os.environ.get('AZURE_OPENAI_DEPLOYMENT', 'gpt-35-turbo')

    # Step 3: for each trace, follow it across all components then ask OpenAI for insights
    for row in rows:
        operation_id = row[0]

        trace_query = f"""
        union requests, dependencies
        | where operation_Id == '{operation_id}'
        | project itemType, name, target, duration, resultCode, success, timestamp
        | order by timestamp asc
        """

        trace_response = logs_client.query_workspace(
            workspace_id=workspace_id,
            query=trace_query,
            timespan=None
        )

        if trace_response.status != 'Success':
            logging.warning(f'Trace query failed for operation_Id {operation_id}: {trace_response.status}')
            continue

        trace_steps = [str(r) for r in trace_response.tables[0].rows]
        if not trace_steps:
            continue

        try:
            prompt = (
                'You are an expert in distributed tracing and API performance. '
                'Given the following trace steps, summarise any performance issues, '
                'bottlenecks, or patterns. Suggest possible root causes and improvements.'
                '\n\nTrace steps:\n' + '\n'.join(trace_steps)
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
            logging.info(f'[{operation_id}] {ai_summary}')
        except Exception as exc:
            logging.error(f'AI analysis failed for operation {operation_id}: {exc}')

