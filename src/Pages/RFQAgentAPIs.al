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
