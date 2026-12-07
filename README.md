# Supplier RFQ Comparison Agent

Supplier RFQ Comparison Agent is a local purchasing portal connected to Microsoft Dynamics 365 Business Central 28. It helps you prepare purchase orders from supplier quotes or reorder from an existing purchase order.

| Workflow | What it does |
| --- | --- |
| **Compare supplier quotes** | Upload PDF, Excel, or CSV quotes. The portal matches suppliers and items to Business Central, shows the source page or row, and compares complete quotes with Last Direct Cost and active purchase price lists. Price increases above 5% and unresolved terms need your review. |
| **Reorder from an existing purchase order** | Search by order number, supplier name, or supplier number. Choose **Create from order** to save a review draft using the source order's supplier, currency, quantities, and prices. |

In both workflows, a person reviews and approves the draft. Business Central then creates a new open purchase order and records its number in the portal. The model extracts evidence and looks up BC records. Approval and purchase order creation run in Business Central.

## Who does what

The purchasing organization is the customer. Its buyer and approver use the portal or the relevant Business Central pages.

| Participant | Role in the workflow |
| --- | --- |
| Supplier | Sends the purchasing organization a quote with items, quantities, and prices. |
| Buyer | Uploads the supplier quotes or selects an existing BC order to copy. Clarifies missing details and can retry a saved RFQ. |
| Approver | Reviews the comparison or source order, confirms price overrides, and authorizes creation of the purchase order. |
| Browser client | Displays the review queue, comparisons, and role-specific controls. Sends each review action with the BC revision the user saw. |
| Python worker | Validates portal requests, reads and writes RFQ records through BC's API, and processes the saved assessment queue. |
| Extraction model | Receives extracted quote text or rows and the reviewer's clarification. Suggests catalog matches through read-only item and vendor lookups. |
| Business Central | Stores the RFQ, comparison, and audit trail. Checks approval against the current revision and creates the open purchase order. |

## Follow a request through the code

| User action or event | Code path |
| --- | --- |
| **Open the portal** | [The browser page](portal/index.html) loads its session, queue, and orders from [the FastAPI service](worker/agent.py). [Portal access](worker/portal_access.py) resolves buyer and approver roles. [The BC client](worker/bc.py) makes company-scoped requests using the worker's Windows identity. |
| **Submit supplier quotes** | The browser posts multipart files to `POST /api/portal/upload-rfq`. The worker extracts evidence with [the quote parser](worker/quotes.py) and saves a `Queued` record through [the RFQ task API](src/Pages/RFQAgentAPIs.al). |
| **Assess a queued RFQ** | [BC's dispatcher](src/Codeunits/RFQAgentEngine.al) wakes [the assessment worker](worker/assessment_queue.py), which also polls for due jobs and expired claims. The worker claims the RFQ, extracts or reuses saved evidence, and compares the quotes using [BC pricing data](src/Pages/RFQCommercialAPIs.al). BC saves the result as `InterventionRequired`, `PendingReview`, or a queued retry or failure. |
| **Submit a clarification, override, or retry** | The browser posts to `/api/portal/tasks/{id}/intervene` or `/api/portal/tasks/{id}/retry`. The worker checks the actor and revision before calling the BC action that requeues the existing RFQ. |
| **Create from an existing order** | The buyer selects an order from `GET /api/portal/purchase-orders`. The browser posts to `/api/portal/purchase-orders/{id}/copy-review`. [The AL copy code](src/Codeunits/RFQPurchaseOrderCopy.al) saves the order's header and line revisions as a pending review. |
| **Approve a purchase** | The portal calls `POST /api/portal/tasks/{id}/approve`, or a native BC approver acts from [the monitor](src/Pages/RFQAgentMonitor.al). [The BC executor](src/Codeunits/RFQAgentEngine.al) checks the reviewed revision, creates the quoted or copied order, and saves its number and the audit entry. |
| **Review past activity** | The portal reads `GET /api/portal/tasks/{id}/audit`. Native BC users can open [Supplier RFQ Audit Entries](src/Pages/RFQAuditPages.al). Both views read the events saved by [the audit code](src/Tables/RFQAudit.al). |

[app.json](app.json) registers the BC extension's identity, version and object range. [The VS Code launch profile](.vscode/launch.json) targets the local BC developer service, and [the worker environment example](worker/.env.example) lists the runtime settings.

## Start the app

Open PowerShell at the repository root. Start the local Business Central 28 service (`BC280`) and use a Windows account with access to the target Business Central company. If you already have a running worker, stop it with **Ctrl+C** in its terminal before starting it again.

1. **Set up Python once.** Use Python 3.11 on Windows. If `worker\.venv` already exists and its dependencies are installed, skip this step.

   ```powershell
   python -m venv .\worker\.venv
   .\worker\.venv\Scripts\python.exe -m pip install -r .\worker\requirements.txt
   ```

2. **Configure the worker.** If `worker\.env` is missing, copy the [example](worker/.env.example).

   ```powershell
   Copy-Item .\worker\.env.example .\worker\.env
   ```

   Put your Groq API key in `LLM_API_KEY`. Keep `BC_SERVER=http://localhost:7048/BC280` and `PORT=8020` for the supplied local setup. If the server lists more than one company, set `BC_COMPANY_ID` to the target company's GUID. For Ollama or vLLM, use the corresponding settings in the example and specify a model that supports tool calls. Restart the worker after changing the file.

3. **Run the worker.** Keep this terminal open.

   ```powershell
   .\worker\.venv\Scripts\python.exe -m worker.agent
   ```

4. **Open the portal.** The [RFQ portal](http://127.0.0.1:8020/) should show **BC connected**. The [health endpoint](http://127.0.0.1:8020/api/health) reports the company ID and whether the worker found model settings.

## Install or upgrade the BC extension

The worker on this branch requires **Supplier RFQ Comparison Agent 1.1.0.0**. To install or upgrade, open the repository in VS Code with the AL Language extension. Run **AL: Download Symbols** and build the package. Publish and synchronize the schema using **Local BC280** in [launch.json](.vscode/launch.json) for development, or use the BC administrator's normal extension upgrade process. The profile uses Windows authentication on developer port `7049`. The Python worker uses the BC API on port `7048`. Keep the existing app ID during the upgrade so BC retains RFQ and order links.

BC's webhook wakes the worker immediately. In **Extension Management**, select **Supplier RFQ Comparison Agent**, choose **Configure**, and enable **Allow HttpClient Requests** to use it. If the server blocks loopback, the BC administrator can check whether `127.0.0.1` is allowed by `NavHttpClientAntiSSRFAllowedAddresses`. The worker also polls the BC queue every 15 seconds. [Microsoft HttpClient documentation](https://learn.microsoft.com/en-us/dynamics365/business-central/dev-itpro/developer/methods-auto/httpclient/httpclient-post-method) · [Business Central server settings for loopback requests](https://learn.microsoft.com/en-us/dynamics365/release-plan/2026wave1/smb/dynamics365-business-central/get-more-secure-outgoing-http-calls-default)

After installing, verify the company and the new API fields from the repository root. The command only reads Business Central.

```powershell
.\worker\.venv\Scripts\python.exe -m worker.verify_installation
```

Use **Tell Me** in Business Central to open **Supplier RFQ Agent Monitor** or **Supplier RFQ Audit Entries**. The monitor shows staging records and the audit page shows new submissions, clarifications, retries, overrides, approvals, and the linked order number. Audit entries start when this extension version is installed.

## Make an order from an existing purchase order

1. In **Business Central purchase orders**, search by order number or supplier and choose **Create from order**.
2. Review the saved draft in **Order review**. Check the supplier, currency, quantities, unit costs, and discounts against the source order.
3. Choose **Approve & Create Purchase Order in BC** to create a new open order. If the source changed while you were reviewing it, start a new review from the purchase-order list.

## Try the sample RFQ

1. Generate the three files if the local `sample_quotes` folder is empty. The command below uses the configured Business Central company.
2. In **New RFQ**, enter a title and upload all three files from `sample_quotes`. Choose **Submit to Business Central**.
3. Open the RFQ in the queue. The samples include a price increase of about 12% and a line described without its BC item number. If the RFQ needs intervention, review the comparison, confirm any unresolved item number in the reply, and select **Approve price increases above 5% for this RFQ** if you accept the sample increase.
4. When the RFQ is ready for approval, check the vendor and proposed lines. Search by item code or description in the line grid. Explain any edits in the approval note. **Approve & Create Purchase Order in BC** creates an actual purchase order in the selected company. Use a test company when practicing this step.

If the saved comparison only needs a price override, select the checkbox and choose **Confirm price override**. The worker uses the saved quotes and checks them against current Business Central records, including when a previous reassessment failed with a model rate limit.

Buyers can choose **Retry assessment** after a failure or after fixing company setup for a review that needs intervention. Transient model and BC failures are retried up to four attempts, with provider retry timing shown in the review where applicable. A worker restart recovers jobs whose 15-minute processing lease has expired. Repeating an approval for a completed review shows the linked order.

Run this from the repository root to generate samples using current items, vendors, and costs. Keep the generated files in your local workspace.

```powershell
.\worker\.venv\Scripts\python.exe -m worker.generate_sample_quotes
```

## Pricing and purchase terms

The matrix compares net unit costs in company currency per BC base unit. It uses exchange rates effective on the BC API session's work date and the item's BC unit conversions. It displays applicable active item purchase price list entries for the vendor or all vendors, including minimum quantities, alongside Last Direct Cost. The recommendation ranks complete quotes for the same quantities by landed cost. Quoted line discounts and freight contribute to that total.

The proposal keeps the winning quote's currency, order quantities, units and line discounts. Set `BC_FREIGHT_GL_ACCOUNT` to a direct-posting purchase freight account when the winning quote includes freight. Give the buyer the discount, tax, or freight terms explicitly if the quote is ambiguous. VAT-inclusive quotes require a stated, applicable percentage. A missing currency or unit uses company currency or the BC base unit.

## Buyer and approver access

The worker listens on loopback. Without named portal accounts, it records the Windows username running the service and gives that local session both roles. For separate identities, generate one hashed account entry per user.

```powershell
.\worker\.venv\Scripts\python.exe -m worker.portal_access buyer1 buyer
.\worker\.venv\Scripts\python.exe -m worker.portal_access approver1 approver
```

Combine the generated entries into one JSON object on a single `RFQ_PORTAL_ACCOUNTS` line in the ignored `worker/.env` file. Restart the worker. Buyers can submit and retry RFQs and start order copies. Approvers can confirm price overrides and approve orders. Both can review comparisons, clarify missing details, and view audit history. For access through a reverse proxy, serve the portal over HTTPS and route to the loopback address.

In BC, assign **RFQ MONITOR** for native review and audit access, **RFQ APPROVE** for native approval, and **RFQ PORTAL SERVICE** to the worker's Windows account. These extension permissions supplement the user's existing Business Central purchasing permissions. BC audit records retain the actual BC user and the authenticated portal actor when one is available.

## Run the checks

```powershell
.\worker\.venv\Scripts\python.exe -m pip install -r .\worker\requirements-test.txt
.\worker\.venv\Scripts\python.exe -m unittest discover -s tests -v
```

The tests use synthetic PDF, Excel, and CSV quotes and a simulated Business Central API. GitHub Actions runs the tests and checks the portal script. Build the AL package locally with BC28 symbols to verify extension compilation.

## Troubleshooting

| Symptom | What to check |
| --- | --- |
| The portal does not open | Check that the worker is running and listening on `127.0.0.1:8020`. If the terminal says the port is in use, look for a worker already running there. |
| The portal says **BC unavailable** | Check the BC280 service and `BC_SERVER`. Confirm the extension is installed and the Windows account running Python has access to the company. |
| An RFQ fails with a model configuration error | Check `LLM_API_KEY`, `LLM_BASE_URL`, and `LLM_MODEL`. Restart the worker and choose **Retry assessment** on the saved RFQ. |
| An RFQ stays queued or reports a webhook error | Check the worker log and the next attempt time in the review. The BC webhook uses port 8020, and a worker on another configured port still polls the queue. |
| The BC web client returns HTTP 500 | Check the local IIS-hosted BC web client separately. The RFQ portal connects through the BC API, so check its health endpoint directly. |
