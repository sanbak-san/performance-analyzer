# Azure Resource Naming Conventions

- All resources will use a prefix (e.g., `paai-` for Performance Analyzer AI) and a short environment tag (e.g., `dev`, `prod`).
- Example: `paai-apim-dev`, `paai-ai-dev`, `paai-law-dev`, `paai-func-dev`

# Infrastructure Plan

- **Resource Group**: All resources in a single group for easy management.
- **API Management (APIM)**: Developer tier for low cost.
- **Application Insights**: Linked to Azure Function and APIM.
- **Log Analytics Workspace**: For centralized logging and queries.
- **Azure Function**: For ingesting and analyzing telemetry data.

# Next Steps
- Add Bicep or ARM templates for resource provisioning.
- Add Python code for data analysis.
- Add deployment and teardown scripts.
