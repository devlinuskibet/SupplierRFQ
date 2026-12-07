// rfqTasks is the worker's company-scoped API for uploads, queue updates,
// and human review actions. SystemId identifies the RFQ in URLs, and BC's
// native ETag protects conditional assessment writes.
page 50300 "RFQ Agent Task API"
{
    PageType = API;
    APIPublisher = 'customSolutions';
    APIGroup = 'procurement';
    APIVersion = 'v1.0';
    EntityName = 'rfqTask';
    EntitySetName = 'rfqTasks';
    SourceTable = "RFQ Agent Staging";
    ODataKeyFields = SystemId;
    DelayedInsert = true;
    DeleteAllowed = false;
    layout
    {
        area(content)
        {
            repeater(Records)
            {
                field(id; Rec.SystemId) { Editable = false; }
                field(reviewVersion; ReviewVersion) { Editable = false; }
                field(entryNo; Rec."Entry No.") { Editable = false; }
                field(rfqTitle; Rec."RFQ Title") {  }
                field(submittedBy; Rec."Submitted By") { }
                field(status; Rec.Status) {  }
                field(selectedVendorNo; Rec."Selected Vendor No.") {  }
                field(confidenceScore; Rec."Confidence Score") {  }
                field(hasPriceAlert; Rec."Has Price Alert") {  }
                field(agentReasoning; Rec."Agent Reasoning") {  }
                field(humanOverrideNote; Rec."Human Override Note") {  }
                field(errorMessage; Rec."Error Message") {  }
                field(createdPoNo; Rec."Created PO No.") { Editable = false; }
                field(sourceOrderId; Rec."Source Purchase Order ID") { Editable = false; }
                field(priceOverrideOnly; PriceOverrideOnly) { Editable = false; }
                field(assessmentAttempts; Rec."Assessment Attempts") { }
                field(nextAssessmentAt; Rec."Next Assessment At") { }
                field(leaseUntil; Rec."Assessment Lease Until") { }
                field(leaseToken; Rec."Assessment Lease Token") { }
                field(extractionCacheJson; ExtractionCache)
                {
                    trigger OnValidate()
                    begin
                        Rec.WriteBlobText(Rec.FieldNo("Extraction Cache JSON"), ExtractionCache);
                    end;
                }
                field(parsedQuotesJson; ParsedQuotes)
                {
                    trigger OnValidate()
                    begin
                        if Rec."Entry No." <> 0 then
                            Error('Source quotes are fixed when the RFQ is submitted.');
                        Rec.WriteBlobText(Rec.FieldNo("Parsed Quotes JSON"), ParsedQuotes);
                    end;
                }
                field(comparisonMatrixJson; ComparisonMatrix)
                {
                    trigger OnValidate()
                    begin
                        Rec.WriteBlobText(Rec.FieldNo("Comparison Matrix JSON"), ComparisonMatrix);
                    end;
                }
                field(proposedPoJson; ProposedPO)
                {
                    trigger OnValidate()
                    begin
                        Rec.WriteBlobText(Rec.FieldNo("Proposed PO JSON"), ProposedPO);
                    end;
                }
            }
        }
    }

    var
        ParsedQuotes: Text;
        ComparisonMatrix: Text;
        ProposedPO: Text;
        ReviewVersion: Text;
        PriceOverrideOnly: Boolean;
        ExtractionCache: Text;

    trigger OnAfterGetRecord()
    begin
        // The worker and portal see the stored JSON and the revision needed
        // to submit a review of this exact record.
        ParsedQuotes := Rec.ReadBlobText(Rec.FieldNo("Parsed Quotes JSON"));
        ComparisonMatrix := Rec.ReadBlobText(Rec.FieldNo("Comparison Matrix JSON"));
        PriceOverrideOnly := Rec.PriceOverrideOnly(ComparisonMatrix);
        ProposedPO := Rec.ReadBlobText(Rec.FieldNo("Proposed PO JSON"));
        ExtractionCache := Rec.ReadBlobText(Rec.FieldNo("Extraction Cache JSON"));
        ReviewVersion := Format(Rec.SystemRowVersion, 0, 9);
    end;

    trigger OnInsertRecord(BelowxRec: Boolean): Boolean
    begin
        // A buyer's quote upload enters the worker queue. Order copies enter
        // through the purchase order API's separate copy review action.
        Rec.TestField(Status, Rec.Status::Queued);
        Rec.TestField("RFQ Title");
        exit(true);
    end;

    trigger OnModifyRecord(): Boolean
    var
        Stored: Record "RFQ Agent Staging";
    begin
        // Clients may claim and assess tasks. Only the bound human actions
        // can requeue an intervention or transition a proposal to Executed.
        Stored.Get(Rec."Entry No.");
        if (Rec."Submitted By" <> Stored."Submitted By") or (Rec."Human Override Note" <> Stored."Human Override Note") then
            Error('Use the intervention action to record a response.');
        if not IsNullGuid(Stored."Source Purchase Order ID") then
            Error('Use the approval action for a purchase order copy.');
        if Stored.Status <> Rec.Status then
            case Stored.Status of
                Stored.Status::Queued:
                    Rec.TestField(Status, Rec.Status::Processing);
                Stored.Status::Processing:
                    if not (Rec.Status in [Rec.Status::Queued, Rec.Status::InterventionRequired, Rec.Status::PendingReview, Rec.Status::Failed]) then
                        Error('Invalid assessment result.');
                else
                    Error('Use the review action for this RFQ.');
            end
        else
            if Stored.Status <> Stored.Status::Processing then
                Error('Only an active assessment can update an RFQ.');
        exit(true);
    end;

    // The worker calls this bound action after the portal approver submits
    // the reviewed revision and any edited quote lines.
    [ServiceEnabled]
    procedure ApproveAndCreatePO(var ActionContext: WebServiceActionContext; expectedVersion: Text; proposedPoJson: Text; portalActor: Text; approvalNote: Text; approvePriceIncreases: Boolean)
    var
        Executor: Codeunit "RFQ PO Proposal Executor";
    begin
        CheckReviewVersion(expectedVersion);
        Executor.CreateLockedPurchaseOrder(Rec, proposedPoJson, portalActor, approvalNote, approvePriceIncreases);
        SetUpdated(ActionContext);
    end;

    // Keep the buyer's clarification or the approver's override on the RFQ
    // and audit it as part of the same requeue operation.
    [ServiceEnabled]
    procedure SubmitInterventionReply(var ActionContext: WebServiceActionContext; expectedVersion: Text; humanOverrideNote: Text; portalActor: Text)
    var
        Audit: Codeunit "RFQ Audit";
        OnlyPriceOverride: Boolean;
    begin
        CheckReviewVersion(expectedVersion);
        OnlyPriceOverride := Rec.PriceOverrideOnly(Rec.ReadBlobText(Rec.FieldNo("Comparison Matrix JSON")));
        if not ((Rec.Status = Rec.Status::Failed) and OnlyPriceOverride) then
            Rec.TestField(Status, Rec.Status::InterventionRequired);
        if (humanOverrideNote.Trim() = '') or (StrLen(humanOverrideNote) > MaxStrLen(Rec."Human Override Note")) then
            Error('Enter an intervention note of 1 to 1024 characters.');
        if OnlyPriceOverride and not humanOverrideNote.StartsWith('[Price increases approved]') then
            Error('Confirm the price increase before resuming this review.');
        Rec."Human Override Note" := CopyStr(humanOverrideNote, 1, MaxStrLen(Rec."Human Override Note"));
        Rec.TestField("Human Override Note");
        Rec.ResetAssessment();
        Rec.Modify(true);
        if humanOverrideNote.StartsWith('[Price increases approved]') then
            Audit.RecordEvent(Rec, 'Price override', portalActor, humanOverrideNote)
        else
            Audit.RecordEvent(Rec, 'Clarification', portalActor, humanOverrideNote);
        SetUpdated(ActionContext);
    end;

    // A buyer can reassess a saved quote RFQ after a failure or intervention.
    [ServiceEnabled]
    procedure RetryAssessment(var ActionContext: WebServiceActionContext; expectedVersion: Text; portalActor: Text)
    var
        Audit: Codeunit "RFQ Audit";
    begin
        CheckReviewVersion(expectedVersion);
        if not (Rec.Status in [Rec.Status::Failed, Rec.Status::InterventionRequired]) then
            Error('This RFQ is not waiting for reassessment.');
        if not IsNullGuid(Rec."Source Purchase Order ID") then
            Error('Order copies do not have a quote assessment.');
        Rec.TestField("Created PO No.", '');
        if Rec.ReadBlobText(Rec.FieldNo("Parsed Quotes JSON")) = '' then
            Error('This RFQ has no saved quotes to reassess.');
        Rec.ResetAssessment();
        Rec.Modify(true);
        Audit.RecordEvent(Rec, 'Retry assessment', portalActor, '');
        SetUpdated(ActionContext);
    end;

    local procedure CheckReviewVersion(ExpectedVersion: Text)
    var
        Version: BigInteger;
    begin
        // The native ETag covers CRUD. Bound actions take the visible revision
        // as a string so JavaScript never truncates Business Central's BigInteger.
        if not Evaluate(Version, ExpectedVersion, 9) then
            Error('Refresh this RFQ before reviewing it.');
        Rec.LockSnapshot(Version);
    end;

    local procedure SetUpdated(var ActionContext: WebServiceActionContext)
    begin
        // Report the RFQ as the updated entity so the client can refresh it.
        ActionContext.SetObjectType(ObjectType::Page);
        ActionContext.SetObjectId(Page::"RFQ Agent Task API");
        ActionContext.AddEntityKey(Rec.FieldNo(SystemId), Rec.SystemId);
        ActionContext.SetResultCode(WebServiceActionResultCode::Updated);
    end;
}

// rfqItems feeds read-only model lookups, cost comparisons and the portal's
// BC item search.
page 50301 "RFQ Item Cost API"
{
    PageType = API;
    APIPublisher = 'customSolutions';
    APIGroup = 'procurement';
    APIVersion = 'v1.0';
    EntityName = 'rfqItem';
    EntitySetName = 'rfqItems';
    SourceTable = Item;
    ODataKeyFields = SystemId;
    Editable = false;
    layout
    {
        area(content)
        {
            repeater(Records)
            {
                field(id; Rec.SystemId) {  }
                field(no; Rec."No.") {  }
                field(description; Rec.Description) {  }
                field(lastDirectCost; Rec."Last Direct Cost") {  }
                field(unitCost; Rec."Unit Cost") {  }
                field(vendorNo; Rec."Vendor No.") {  }
                field(inventory; Rec.Inventory) {  }
                field(blocked; Rec.Blocked) {  }
                field(purchasingBlocked; Rec."Purchasing Blocked") { }
                field(baseUnitOfMeasure; Rec."Base Unit of Measure") {  }
            }
        }
    }

}

// rfqVendors lets the worker validate supplier matches against the company catalog.
page 50302 "RFQ Vendor API"
{
    PageType = API;
    APIPublisher = 'customSolutions';
    APIGroup = 'procurement';
    APIVersion = 'v1.0';
    EntityName = 'rfqVendor';
    EntitySetName = 'rfqVendors';
    SourceTable = Vendor;
    ODataKeyFields = SystemId;
    Editable = false;
    layout
    {
        area(content)
        {
            repeater(Records)
            {
                field(id; Rec.SystemId) {  }
                field(no; Rec."No.") {  }
                field(name; Rec.Name) {  }
                field(paymentTermsCode; Rec."Payment Terms Code") {  }
                field(currencyCode; Rec."Currency Code") {  }
                field(blocked; Rec.Blocked) {  }
            }
        }
    }

}

// rfqPurchaseOrders supplies the buyer's order list and search results.
// Its bound action snapshots a selected order as a separate RFQ review.
page 50303 "RFQ Purchase Order API"
{
    PageType = API;
    APIPublisher = 'customSolutions';
    APIGroup = 'procurement';
    APIVersion = 'v1.0';
    EntityName = 'rfqPurchaseOrder';
    EntitySetName = 'rfqPurchaseOrders';
    SourceTable = "Purchase Header";
    ODataKeyFields = SystemId;
    SourceTableView = where("Document Type" = const(Order));
    Editable = false;
    layout
    {
        area(content)
        {
            repeater(Records)
            {
                field(id; Rec.SystemId) {  }
                field(no; Rec."No.") {  }
                field(buyFromVendorNo; Rec."Buy-from Vendor No.") {  }
                field(buyFromVendorName; Rec."Buy-from Vendor Name") {  }
                field(orderDate; Rec."Order Date") {  }
                field(status; Rec.Status) {  }
                field(amountIncludingVat; Rec."Amount Including VAT") {  }
                field(currencyCode; Rec."Currency Code") {  }
                field(vendorQuoteNo; Rec."Vendor Quote No.") {  }
            }
        }
    }

    [ServiceEnabled]
    procedure CreateCopyReview(var ActionContext: WebServiceActionContext; draftId: Guid; portalActor: Text)
    var
        Draft: Record "RFQ Agent Staging";
        OrderCopy: Codeunit "RFQ Purchase Order Copy";
    begin
        OrderCopy.CreateReview(Rec, Draft, draftId, portalActor);
        // The action starts on the source order but creates an RFQ review
        // record, which the client addresses by its new staging SystemId.
        ActionContext.SetObjectType(ObjectType::Page);
        ActionContext.SetObjectId(Page::"RFQ Agent Task API");
        ActionContext.AddEntityKey(Draft.FieldNo(SystemId), Draft.SystemId);
        ActionContext.SetResultCode(WebServiceActionResultCode::Created);
    end;

}

