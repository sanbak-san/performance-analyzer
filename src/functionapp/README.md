# Azure Function: Analyze APIM Performance

This folder will contain the code for an Azure Function that runs in the cloud and analyzes API Management performance data from Log Analytics or Application Insights.

## Plan
- The function will be triggered on a schedule (Timer Trigger) or via HTTP.
- It will query Log Analytics for APIM telemetry using Kusto Query Language (KQL).
- The function will process and summarize the data, and optionally send results to email, Teams, or another endpoint.
- All logic runs natively in Azure for easy maintenance and scalability.

## Next Steps
- Add a sample Azure Function (Python or C#) for querying and analyzing APIM data.
- Update Bicep to deploy the function with required permissions and settings.
