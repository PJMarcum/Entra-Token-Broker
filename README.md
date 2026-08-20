# Entra Token Broker

An independent, self-hostable token broker for Microsoft Entra workload identity federation. You deploy it into your own Azure subscription. A managed device authenticates to it with its Microsoft Entra Join client certificate (mutual TLS), and the broker returns a short-lived, device-bound signed assertion that the device exchanges for a Microsoft Entra token. This lets scripts and agents on managed devices obtain Entra tokens without a client secret distributed to the device.

> **Disclaimer:** This is a personal, independent project by John Marcum. It is not affiliated with, endorsed by, or supported by any employer. It is provided AS IS and WITH ALL FAULTS, with no warranty and no support of any kind. You assume all risk arising from its deployment and use. USE AT YOUR OWN RISK.

## Deploy to Azure

[![Deploy to Azure](https://aka.ms/deploytoazurebutton)](https://portal.azure.com/#create/Microsoft.Template/uri/https%3A%2F%2Fraw.githubusercontent.com%2FPJMarcum%2FEntra-Token-Broker%2Fmain%2Fdeploy%2Fazuredeploy.json/createUIDefinitionUri/https%3A%2F%2Fraw.githubusercontent.com%2FPJMarcum%2FEntra-Token-Broker%2Fmain%2Fdeploy%2FcreateUiDefinition.json)

This deploys the broker as an Azure App Service that runs from this repository's latest published GitHub Release. You need Owner or User Access Administrator on the target resource group, because the template grants the site's managed identity a site-scoped role for in-place updates.

Note: the Deploy button pulls the runtime from the latest Release in this repo, so it works once a release has been published.

## After deploying

The postdeploy folder has the onboarding and update tooling. See [postdeploy/README.md](postdeploy/README.md).

## What is in this repository

This is the public installer: the Azure deployment templates (deploy/) and post-deploy scripts (postdeploy/). The application source is kept in a separate private repository, and the compiled runtime is distributed through this repository's GitHub Releases.

## License

MIT. See [LICENSE](LICENSE).
