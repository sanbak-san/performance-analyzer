import logging
import os
import azure.functions as func
from azure.identity import DefaultAzureCredential
from azure.monitor.query import LogsQueryClient
import os
import logging
import azure.functions as func
from azure.identity import ManagedIdentityCredential
from azure.monitor.query import LogsQueryClient
import openai
from azure.identity import DefaultAzureCredential

# Timer trigger entry point
def main(mytimer: func.TimerRequest) -> None:
    utc_timestamp = (mytimer.schedule_status.last if mytimer.schedule_status else None)
    logging.info(f'Function triggered at {utc_timestamp}')

    # Use managed identity for authentication
    credential = ManagedIdentityCredential()
    client = LogsQueryClient(credential)
    workspace_id = os.environ.get('LOG_ANALYTICS_WORKSPACE_ID', 'replace-with-workspace-id')

    # Query to get recent APIM requests and their operation_Id (trace id)
    apim_query = """
    requests
    | where cloud_RoleName == 'apim' and timestamp > ago(1h)
    | project operation_Id, name, url, duration, resultCode, success, timestamp
    """

    apim_response = client.query_workspace(
        workspace_id=workspace_id,
        query=apim_query,
        timespan=None
    )

    if apim_response.status == 'Success':
        for row in apim_response.tables[0].rows:
            operation_id = row[0]
            logging.info(f"APIM Request: {row}")
            # For each operation_Id, follow the trace through dependencies and other telemetry
            trace_query = f"""
            union requests, dependencies
            | where operation_Id == '{operation_id}'
            | project type, name, target, duration, resultCode, success, timestamp
            | order by timestamp asc
            """
            trace_response = client.query_workspace(
                workspace_id=workspace_id,
                query=trace_query,
                timespan=None
            )
            if trace_response.status == 'Success':
                trace_steps = [str(trace_row) for trace_row in trace_response.tables[0].rows]
                # AI analysis using Azure OpenAI (assumes environment variables for endpoint and key)
                openai.api_type = "azure_ad"
                openai.api_base = os.environ.get("AZURE_OPENAI_ENDPOINT", "")
                openai.api_version = "2023-05-15"
                # Use managed identity (DefaultAzureCredential) for authentication
                openai_token = DefaultAzureCredential().get_token("https://cognitiveservices.azure.com/.default").token
                try:
                    prompt = (
                        "You are an expert in distributed tracing and API performance. "
                        "Given the following trace steps, summarize any performance issues, bottlenecks, or patterns. "
                        "Suggest possible root causes and improvements.\n\nTrace steps:\n" + "\n".join(trace_steps)
                    )
                    response = openai.ChatCompletion.create(
                        engine=os.environ.get("AZURE_OPENAI_DEPLOYMENT", "gpt-35-turbo"),
                        messages=[{"role": "system", "content": "You are an API performance expert."},
                                  {"role": "user", "content": prompt}],
                        max_tokens=300,
                        azure_ad_token=openai_token
                    )
                    ai_summary = response.choices[0].message["content"]
                    logging.info(f"AI Analysis for operation {operation_id}: {ai_summary}")
                except Exception as e:
                    logging.error(f"AI analysis failed: {e}")
            else:
                logging.error(f"Trace query failed for operation_Id {operation_id}: {trace_response.status}")
    else:
        logging.error(f"APIM query failed: {apim_response.status}")
