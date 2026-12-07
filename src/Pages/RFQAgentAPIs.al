// SystemId survives renumbering and is unique within the company. Use it for
// OData URLs, and leave BC's native @odata.etag in charge of conditional updates.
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
                field(parsedQuotesJson; ParsedQuotes)
                {
                    trigger OnValidate()
                    begin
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

    trigger OnAfterGetRecord()
    begin
        ParsedQuotes := Rec.ReadBlobText(Rec.FieldNo("Parsed Quotes JSON"));
        ComparisonMatrix := Rec.ReadBlobText(Rec.FieldNo("Comparison Matrix JSON"));
        PriceOverrideOnly := Rec.PriceOverrideOnly(ComparisonMatrix);
        ProposedPO := Rec.ReadBlobText(Rec.FieldNo("Proposed PO JSON"));
        ReviewVersion := Format(Rec.SystemRowVersion, 0, 9);
    end;

    trigger OnInsertRecord(BelowxRec: Boolean): Boolean
    begin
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
        if not IsNullGuid(Stored."Source Purchase Order ID") then
            Error('Use the approval action for a purchase order copy.');
        if Stored.Status <> Rec.Status then
            case Stored.Status of
                Stored.Status::Queued:
                    Rec.TestField(Status, Rec.Status::Processing);
                Stored.Status::Processing:
                    if not (Rec.Status in [Rec.Status::InterventionRequired, Rec.Status::PendingReview, Rec.Status::Failed]) then
                        Error('Invalid assessment result.');
                else
                    Error('Use the review action for this RFQ.');
            end
        else
            if Stored.Status in [Stored.Status::Executed, Stored.Status::Rejected, Stored.Status::Failed] then
                Error('This RFQ is closed.');
        exit(true);
    end;

    [ServiceEnabled]
    procedure ApproveAndCreatePO(var ActionContext: WebServiceActionContext; expectedVersion: Text; proposedPoJson: Text)
    var
        Executor: Codeunit "RFQ PO Proposal Executor";
    begin
        CheckReviewVersion(expectedVersion);
        if IsNullGuid(Rec."Source Purchase Order ID") then
            Rec.WriteBlobText(Rec.FieldNo("Proposed PO JSON"), proposedPoJson);
        Executor.CreateLockedPurchaseOrder(Rec, proposedPoJson);
        SetUpdated(ActionContext);
    end;

    [ServiceEnabled]
    procedure SubmitInterventionReply(var ActionContext: WebServiceActionContext; expectedVersion: Text; humanOverrideNote: Text)
    var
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
        Rec.Status := Rec.Status::Queued;
        Clear(Rec."Error Message");
        Rec.Modify(true);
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
        ActionContext.SetObjectType(ObjectType::Page);
        ActionContext.SetObjectId(Page::"RFQ Agent Task API");
        ActionContext.AddEntityKey(Rec.FieldNo(SystemId), Rec.SystemId);
        ActionContext.SetResultCode(WebServiceActionResultCode::Updated);
    end;
}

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
                field(baseUnitOfMeasure; Rec."Base Unit of Measure") {  }
            }
        }
    }

}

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
    procedure CreateCopyReview(var ActionContext: WebServiceActionContext; draftId: Guid)
    var
        Draft: Record "RFQ Agent Staging";
        OrderCopy: Codeunit "RFQ Purchase Order Copy";
    begin
        OrderCopy.CreateReview(Rec, Draft, draftId);
        // The action starts on the source order but creates an RFQ review
        // record, which the client addresses by its new staging SystemId.
        ActionContext.SetObjectType(ObjectType::Page);
        ActionContext.SetObjectId(Page::"RFQ Agent Task API");
        ActionContext.AddEntityKey(Draft.FieldNo(SystemId), Draft.SystemId);
        ActionContext.SetResultCode(WebServiceActionResultCode::Created);
    end;

}

