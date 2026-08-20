# Alerting Setup — turning the broker's KQL into notifications

How to wire the queries in [`SECURITY-ALERTS.kql`](SECURITY-ALERTS.kql) into Azure Monitor alerts that notify your team. Each query becomes one **alert rule**; every rule points at an **action group** that delivers the notification (email, SMS, Teams/Slack webhook, or your ITSM/SIEM). This is the *detect* layer; the *prevent* layer is [../../CONDITIONAL-ACCESS.md](../../CONDITIONAL-ACCESS.md). Signals and thresholds are described in [../../OPERATIONS.md](../../OPERATIONS.md) §4.

---

## 1. The two data sources (and their prerequisites)

The queries run against two different backends. Know which is which before you create rules.

| Source | Tables | What it catches | Prerequisite |
|---|---|---|---|
| **Broker telemetry** (data plane) | `traces`, `requests` | Issuance/denial audit events, rate-limit 429s (queries 1–9) | Workspace-based Application Insights — **provisioned by the deploy template**; already flowing. |
| **Azure Activity Log** (control plane) | `AzureActivity` | App Service config writes, Key Vault policy/RBAC, FIC/role changes (queries 0, 10, 11) | The subscription **Activity Log must be sent to the workspace** (Monitor → Activity log → Export Activity Logs → add a diagnostic setting to the broker's Log Analytics workspace). |
| **Entra audit** (control plane) | `AuditLogs` | Added SP credentials (query 12) | **Entra ID diagnostic settings** exporting `AuditLogs` to the workspace (Entra ID → Diagnostic settings). |

> Control-plane rules can alternatively be built as **native Activity Log alerts** (see §5), which need no workspace export at all — often the simpler choice for the control-plane signals.

---

## 2. Step 1 — Create an action group (the notification target)

An action group is the "who gets told and how." Create one (or a few, by severity) and reuse it across rules.

**Portal:** Monitor → Alerts → Action groups → Create. Add actions: Email/SMS, or a **Webhook** (Teams/Slack incoming webhook), or **Secure Webhook / ITSM** for ServiceNow, or **Event Hub** to fan out to a SIEM.

**CLI:**
```bash
az monitor action-group create \
  -g SCA_Token_Broker_0_1_1 -n ag-token-broker-sec --short-name tbsec \
  --action email SecOps secops@yourcompany.com
# add a webhook (Teams/Slack) target:
az monitor action-group update -g SCA_Token_Broker_0_1_1 -n ag-token-broker-sec \
  --add-action webhook TeamsHook https://outlook.office.com/webhook/...
```

Note the action group's resource ID — every alert rule references it.

---

## 3. Step 2 — Create a log-search alert rule per query

Each numbered query in `SECURITY-ALERTS.kql` becomes one **scheduled query rule** scoped to the broker's Log Analytics workspace.

**Portal:** Monitor → Alerts → Create → **Alert rule** → Scope = the broker's **Log Analytics workspace** → Condition = **Custom log search** → paste one query → set the **measure** to `Table rows`, **aggregation = Count**, **operator/threshold** per the table in §4 → set **frequency** and **lookback** to match the query's `ago()` window → attach the action group → set **severity** → name it after the query.

**CLI** (one rule; repeat per query):
```bash
az monitor scheduled-query create \
  -g SCA_Token_Broker_0_1_1 -n "TokenBroker-DeviceKeyMismatch" \
  --scopes "/subscriptions/<sub>/resourceGroups/SCA_Token_Broker_0_1_1/providers/Microsoft.OperationalInsights/workspaces/<workspace>" \
  --condition "count 'q' > 0" \
  --condition-query q="traces | where timestamp > ago(15m) | where customDimensions.AuditEvent == 'AssertionDenied' | where tostring(customDimensions.Reason) == 'device_key_mismatch'" \
  --evaluation-frequency 5m --window-size 15m \
  --severity 2 \
  --action-groups "/subscriptions/<sub>/resourceGroups/SCA_Token_Broker_0_1_1/providers/microsoft.insights/actionGroups/ag-token-broker-sec" \
  --description "Forged/mismatched device key presented, or a device key roll not yet propagated."
```

**ARM** (parameterize the query/threshold and loop; one resource per rule):
```json
{
  "type": "Microsoft.Insights/scheduledQueryRules",
  "apiVersion": "2023-03-15-preview",
  "name": "TokenBroker-DeviceKeyMismatch",
  "location": "[resourceGroup().location]",
  "properties": {
    "severity": 2,
    "enabled": true,
    "evaluationFrequency": "PT5M",
    "windowSize": "PT15M",
    "scopes": [ "[parameters('workspaceResourceId')]" ],
    "criteria": {
      "allOf": [
        {
          "query": "traces | where timestamp > ago(15m) | where customDimensions.AuditEvent == 'AssertionDenied' | where tostring(customDimensions.Reason) == 'device_key_mismatch'",
          "timeAggregation": "Count",
          "operator": "GreaterThan",
          "threshold": 0,
          "failingPeriods": { "numberOfEvaluationPeriods": 1, "minFailingPeriodsToAlert": 1 }
        }
      ]
    },
    "actions": { "actionGroups": [ "[parameters('actionGroupId')]" ] }
  }
}
```

Keep the rule's `windowSize` equal to the query's `ago()` window, and set `evaluationFrequency` to a fraction of it (e.g. 5-minute checks on a 15-minute window) so nothing is missed and alerts aren't duplicated.

---

## 4. Recommended severity, cadence, and threshold per query

Sev0 = critical/page, Sev1 = high, Sev2 = warning, Sev3 = informational. Tune to your fleet size.

| # | Signal | Source | Sev | Frequency / Window | Fire when |
|---|---|---|---|---|---|
| 0 | App Service config / `WEBSITE_RUN_FROM_PACKAGE` write | AzureActivity | **1** | 5m / 1h | any row outside a known deploy window |
| 1 | `device_key_mismatch` | traces | 2 | 5m / 15m | count > 0 |
| 2 | `device_not_in_tenant` | traces | 2 | 5m / 15m | count > 0 |
| 3 | one `deviceId`, many source IPs | traces | **1** | 15m / 1h | distinct IPs ≥ 5 (tune) |
| 4 | disabled / non-compliant attempts | traces | 3 | 15m / 15m | count > ~5 (some churn is normal) |
| 5 | off-hours issuance | traces | 3 | 15m / 1h | count > your baseline |
| 6 | `graph_degraded_accept` | traces | 2 | 15m / 15m | count > 0 |
| 7 | `directory_unavailable` | traces | 2 | 5m / 15m | sustained > 0 (grant lost / Graph down) |
| 8 | `/token` 429 rate-limit hits | requests | 3 | 5m / 15m | count > baseline |
| 9 | overall denial-rate spike | traces | 2 | 15m / 30m | denyRate > 0.2 AND total above a floor |
| 10 | Key Vault policy / RBAC change | AzureActivity | **1** | 5m / 1h | any row on the broker vault |
| 11 | FIC / role-assignment change on the identity | AzureActivity | **1** | 5m / 1h | any row on the UAMI or DCR scope |
| 12 | added SP credential | AuditLogs | **1** | 1h / 6h | any row (review vs change record) |

The four Sev1 control-plane rules (0, 10, 11, 12) are the ones that matter most: they are the non-supply-chain break-in paths. Route them to a channel a human sees immediately, not just email.

---

## 5. Control-plane alerts without the workspace (native Activity Log alerts)

If you would rather not export the Activity Log to the workspace, create the control-plane rules (0, 10, 11) as **Activity Log alerts** directly:

**Portal:** Monitor → Alerts → Create → Alert rule → Scope = the **resource group** (or subscription) → Condition = **Activity log** → pick the operation (e.g. `Microsoft.Web/sites/config/write`, `Microsoft.KeyVault/vaults/accessPolicies/write`, `Microsoft.ManagedIdentity/userAssignedIdentities/federatedIdentityCredentials/write`).

**CLI:**
```bash
az monitor activity-log alert create \
  -g SCA_Token_Broker_0_1_1 -n "TokenBroker-SiteConfigWrite" \
  --scope "/subscriptions/<sub>/resourceGroups/SCA_Token_Broker_0_1_1" \
  --condition category=Administrative and operationName=Microsoft.Web/sites/config/write \
  --action-group "/subscriptions/<sub>/resourceGroups/SCA_Token_Broker_0_1_1/providers/microsoft.insights/actionGroups/ag-token-broker-sec" \
  --description "App Service config write on the broker — verify against your change record."
```

Activity Log alerts are near-real-time and need no query tuning, which makes them a good fit for "any change to these resources is notable."

---

## 6. Tune, test, and reduce noise

- **Baseline first.** Run each query in the workspace's **Logs** blade over a normal day to learn the natural volume (queries 4, 5, 8, 9 have expected churn). Set thresholds above that before enabling — or deploy the rule **disabled / low severity** for a week and review.
- **Suppress deploy-window noise.** Queries 0/10/11 fire on legitimate deploys. Either mute them during a change window, or annotate deploys and correlate. The self-pin's one-time `WEBSITE_RUN_FROM_PACKAGE` write by the site's own managed identity on first boot is expected — filter `Caller` to exclude it.
- **Test a rule end-to-end.** Trigger a benign instance (for query 2, hit `/token` from a non-enrolled cert; for query 0, change a harmless app setting) and confirm the notification arrives. The lab harness (`test/Test-BrokerValidation.ps1`) already generates `device_key_mismatch` / `device_not_in_tenant` events you can alert-test against.
- **Route by severity.** Sev1 control-plane → paging channel; Sev2 → SecOps queue; Sev3 → dashboard/digest. Use separate action groups per tier.
- **Forward to your SIEM.** For central correlation, add an **Event Hub** action (or export the workspace) so these land alongside the rest of your security telemetry.

---

**Bottom line:** create one action group, then one alert rule per query in `SECURITY-ALERTS.kql` (or native Activity Log alerts for the control-plane ones), using the severity/cadence table above. Prioritize the four Sev1 control-plane rules — they cover the paths a real attacker would actually take.
