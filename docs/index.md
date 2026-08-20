# Entra Token Broker

An Azure App Service, deployed in your own tenant, that lets an unattended workload on an Entra-joined device (a script, an agent, a scheduled task) obtain a short-lived Microsoft Entra access token using the device's own Entra Join certificate, with no shared, reusable secret placed on the device.

> **Disclaimer.** This is a personal, independent project by John Marcum. It is not affiliated with, endorsed by, or supported by any employer. It is provided AS IS and WITH ALL FAULTS, with no warranty and no support of any kind. USE AT YOUR OWN RISK.

## Deploy

[![Deploy to Azure](https://aka.ms/deploytoazurebutton)](https://portal.azure.com/#create/Microsoft.Template/uri/https%3A%2F%2Fraw.githubusercontent.com%2FPJMarcum%2FEntra-Token-Broker%2Fmain%2Fdeploy%2Fazuredeploy.json/createUIDefinitionUri/https%3A%2F%2Fraw.githubusercontent.com%2FPJMarcum%2FEntra-Token-Broker%2Fmain%2Fdeploy%2FcreateUiDefinition.json)

Works once a runtime release has been published. Needs Owner or User Access Administrator on the target resource group.

## How it works

```
device  --(mTLS, Entra Join cert)-->  broker  --(verify key via Graph, sign in Key Vault)-->  signed assertion
signed assertion  -->  Microsoft Entra (federated credential)  -->  resource access token
```

The device proves possession of its own TPM-bound key; the broker distributes no reusable secret and its signing key never leaves Key Vault.

## Documentation

- [Full overview and problem statement](https://github.com/PJMarcum/Entra-Token-Broker#readme)
- [Operations runbook](https://github.com/PJMarcum/Entra-Token-Broker/blob/main/OPERATIONS.md)
- [Conditional Access guidance](https://github.com/PJMarcum/Entra-Token-Broker/blob/main/CONDITIONAL-ACCESS.md)

The application source is maintained privately. The compiled runtime ships via [GitHub Releases](https://github.com/PJMarcum/Entra-Token-Broker/releases).
