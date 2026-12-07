// This executor runs after an explicit approval in the portal or BC monitor.
// The assessment flow only prepares the proposal the approver sees.
codeunit 50300 "RFQ PO Proposal Executor"
{
    procedure CreatePurchaseOrderFromStaging(var StagingRec: Record "RFQ Agent Staging")
    begin
        // The native BC monitor approves the stored proposal directly.
        StagingRec.LockSnapshot(StagingRec.SystemRowVersion);
        CreateLockedPurchaseOrder(StagingRec, StagingRec.ReadBlobText(StagingRec.FieldNo("Proposed PO JSON")), '', '', false);
    end;

    // Keep the new order, executed RFQ state, and audit entry in one transaction
    // so the caller can confirm the result from the RFQ.
    [CommitBehavior(CommitBehavior::Error)]
    internal procedure CreateLockedPurchaseOrder(var StagingRec: Record "RFQ Agent Staging"; ProposalText: Text; PortalActor: Text; ApprovalNote: Text; ApprovePriceIncreases: Boolean)
    var
        PurchaseHeader: Record "Purchase Header";
        OrderCopy: Codeunit "RFQ Purchase Order Copy";
        Audit: Codeunit "RFQ Audit";
        AcceptIncrease: Boolean;
    begin
        StagingRec.TestField(Status, StagingRec.Status::PendingReview);
        StagingRec.TestField("Created PO No.", '');
        // A quote proposal carries the approved lines. A reorder uses BC's
        // native copy path against the saved source document.
        if IsNullGuid(StagingRec."Source Purchase Order ID") then begin
            if StrLen(ApprovalNote) > 1024 then
                Error('Shorten the approval note to 1024 characters.');
            if (ProposalText <> StagingRec.ReadBlobText(StagingRec.FieldNo("Proposed PO JSON"))) and (ApprovalNote.Trim() = '') then
                Error('Explain the changes to the assessed purchase lines.');
            if ApprovePriceIncreases and (ApprovalNote.Trim() = '') then
                Error('Explain the price override in the approval note.');
            AcceptIncrease := ApprovePriceIncreases or
                ((ApprovalNote.Trim() = '') and StagingRec."Human Override Note".StartsWith('[Price increases approved]'));
            CreateQuotedOrder(StagingRec, ProposalText, PurchaseHeader, AcceptIncrease);
            StagingRec.WriteBlobText(StagingRec.FieldNo("Proposed PO JSON"), ProposalText);
        end else begin
            if ApprovePriceIncreases then
                Error('An order copy uses the original purchase terms.');
            OrderCopy.CopyReviewedOrder(StagingRec, PurchaseHeader);
        end;

        StagingRec."Created PO No." := PurchaseHeader."No.";
        StagingRec.Validate("Selected Vendor No.", PurchaseHeader."Buy-from Vendor No.");
        StagingRec.Status := StagingRec.Status::Executed;
        StagingRec.Modify(true);
        if ApprovePriceIncreases then
            Audit.RecordEvent(StagingRec, 'Price override at approval', PortalActor, ApprovalNote);
        Audit.RecordEvent(StagingRec, 'Approved', PortalActor, ApprovalNote);
    end;

    local procedure CreateQuotedOrder(var StagingRec: Record "RFQ Agent Staging"; ProposalText: Text; var PurchaseHeader: Record "Purchase Header"; AcceptIncrease: Boolean)
    var
        Vendor: Record Vendor;
        GLAccount: Record "G/L Account";
        Proposal: JsonObject;
        Lines: JsonArray;
        Line: JsonToken;
        VendorNo: Text;
        QuoteNo: Text;
        CurrencyCode: Text;
        FreightAccount: Text;
        FreightCost: Decimal;
        LineNo: Integer;
    begin
        // Validate the reviewed supplier and order terms before inserting lines.
        Proposal.ReadFrom(ProposalText);
        VendorNo := Proposal.GetText('vendorNo');
        if StrLen(VendorNo) > MaxStrLen(Vendor."No.") then
            Error('Vendor number exceeds the BC field length.');
        Vendor.Get(VendorNo);
        Vendor.TestField(Blocked, Vendor.Blocked::" ");
        QuoteNo := Proposal.GetText('vendorQuoteNo', true);
        if QuoteNo = '' then
            QuoteNo := StrSubstNo('RFQ-%1', StagingRec."Entry No.");
        if StrLen(QuoteNo) > MaxStrLen(PurchaseHeader."Vendor Quote No.") then
            Error('Vendor quote number exceeds the BC field length.');
        Lines := Proposal.GetArray('lines');
        if (Lines.Count() = 0) or (Lines.Count() > 500) then
            Error('The proposal needs between 1 and 500 item lines.');
        CurrencyCode := Proposal.GetText('currencyCode', true);
        if StrLen(CurrencyCode) > MaxStrLen(PurchaseHeader."Currency Code") then
            Error('Currency code exceeds the BC field length.');

        PurchaseHeader.Init();
        PurchaseHeader."Document Type" := PurchaseHeader."Document Type"::Order;
        PurchaseHeader.Insert(true);
        PurchaseHeader.Validate("Buy-from Vendor No.", Vendor."No.");
        PurchaseHeader.Validate("Currency Code", CurrencyCode);
        PurchaseHeader.Validate("Prices Including VAT", false);
        PurchaseHeader.Validate("Vendor Quote No.", QuoteNo);
        PurchaseHeader.Modify(true);
        foreach Line in Lines do begin
            LineNo += 10000;
            InsertQuotedLine(PurchaseHeader, Line.AsObject(), LineNo, AcceptIncrease);
        end;

        FreightCost := Proposal.GetDecimal('freightCost', true);
        if FreightCost < 0 then
            Error('Freight cannot be negative.');
        if FreightCost > 0 then begin
            FreightAccount := Proposal.GetText('freightAccount');
            if StrLen(FreightAccount) > MaxStrLen(GLAccount."No.") then
                Error('Freight account exceeds the BC field length.');
            GLAccount.Get(FreightAccount);
            GLAccount.TestField(Blocked, false);
            GLAccount.TestField("Direct Posting", true);
            InsertFreightLine(PurchaseHeader, GLAccount."No.", FreightCost, LineNo + 10000);
        end;
    end;

    local procedure InsertQuotedLine(Header: Record "Purchase Header"; QuoteLine: JsonObject; LineNo: Integer; AcceptIncrease: Boolean)
    var
        PurchLine: Record "Purchase Line";
        Item: Record Item;
        ItemNo: Text;
        UnitOfMeasureCode: Text;
        Qty: Decimal;
        Cost: Decimal;
        Discount: Decimal;
        NetBaseLCY: Decimal;
    begin
        ItemNo := QuoteLine.GetText('itemNo');
        if StrLen(ItemNo) > MaxStrLen(Item."No.") then
            Error('Item number exceeds the BC field length.');
        Item.Get(ItemNo);
        Item.TestField(Blocked, false);
        Item.TestField("Purchasing Blocked", false);
        Qty := QuoteLine.GetDecimal('quantity');
        Cost := QuoteLine.GetDecimal('unitCost');
        Discount := QuoteLine.GetDecimal('discountPct', true);
        if (Qty <= 0) or (Cost < 0) or (Discount < 0) or (Discount > 100) then
            Error('Check quantity, unit cost and discount for %1.', ItemNo);
        UnitOfMeasureCode := QuoteLine.GetText('unitOfMeasure', true);
        if UnitOfMeasureCode = '' then
            UnitOfMeasureCode := Item."Base Unit of Measure";
        if StrLen(UnitOfMeasureCode) > MaxStrLen(PurchLine."Unit of Measure Code") then
            Error('Unit of measure code exceeds the BC field length.');
        PurchLine.Init();
        PurchLine."Document Type" := Header."Document Type";
        PurchLine."Document No." := Header."No.";
        PurchLine."Line No." := LineNo;
        PurchLine.Validate(Type, PurchLine.Type::Item);
        PurchLine.Validate("No.", Item."No.");
        PurchLine.Validate("Unit of Measure Code", UnitOfMeasureCode);
        PurchLine.Validate(Quantity, Qty);
        // Recheck against the current item cost after BC resolves the UOM
        // and the purchase header's exchange rate.
        if PurchLine."Qty. per Unit of Measure" <= 0 then
            Error('Check the unit of measure for %1.', ItemNo);
        NetBaseLCY := Cost * (1 - Discount / 100) / PurchLine."Qty. per Unit of Measure";
        if Header."Currency Code" <> '' then begin
            Header.TestField("Currency Factor");
            NetBaseLCY := NetBaseLCY / Header."Currency Factor";
        end;
        if (Item."Last Direct Cost" > 0) and (NetBaseLCY > Item."Last Direct Cost" * 1.05) and not AcceptIncrease then
            Error('The current price for %1 exceeds Last Direct Cost by more than 5 percent. Confirm the price override.', ItemNo);
        // Item, UOM and quantity validation can invoke BC pricing. Apply the
        // approved net quote last so quantity breaks cannot replace that price.
        PurchLine.Validate("Direct Unit Cost", Cost);
        PurchLine.Validate("Line Discount %", Discount);
        PurchLine.Validate("Allow Invoice Disc.", false);
        PurchLine.Insert(true);
    end;

    local procedure InsertFreightLine(Header: Record "Purchase Header"; AccountNo: Code[20]; FreightCost: Decimal; LineNo: Integer)
    var
        PurchLine: Record "Purchase Line";
    begin
        // Record quoted freight as its own line on the buyer's configured account.
        PurchLine.Init();
        PurchLine."Document Type" := Header."Document Type";
        PurchLine."Document No." := Header."No.";
        PurchLine."Line No." := LineNo;
        PurchLine.Validate(Type, PurchLine.Type::"G/L Account");
        PurchLine.Validate("No.", AccountNo);
        PurchLine.Validate(Quantity, 1);
        PurchLine.Validate("Direct Unit Cost", FreightCost);
        PurchLine.Validate("Line Discount %", 0);
        PurchLine.Validate("Allow Invoice Disc.", false);
        PurchLine.Insert(true);
    end;
}

// Record submissions when BC saves them and notify the worker about queued RFQs.
codeunit 50301 "RFQ Agent Events"
{
    [EventSubscriber(ObjectType::Table, Database::"RFQ Agent Staging", 'OnAfterInsertEvent', '', false, false)]
    local procedure AfterInsert(var Rec: Record "RFQ Agent Staging"; RunTrigger: Boolean)
    var
        Audit: Codeunit "RFQ Audit";
    begin
        if Rec.IsTemporary() then
            exit;
        if Rec.Status = Rec.Status::Queued then begin
            Audit.RecordEvent(Rec, 'Submitted', Rec."Submitted By", Rec."RFQ Title");
            Schedule(Rec);
        end else
            if not IsNullGuid(Rec."Source Purchase Order ID") then
                Audit.RecordEvent(Rec, 'Copy review submitted', Rec."Submitted By", Rec."RFQ Title");
    end;

    [EventSubscriber(ObjectType::Table, Database::"RFQ Agent Staging", 'OnAfterModifyEvent', '', false, false)]
    local procedure AfterModify(var Rec: Record "RFQ Agent Staging"; var xRec: Record "RFQ Agent Staging"; RunTrigger: Boolean)
    begin
        // The API can also requeue a failed review whose saved comparison
        // needs only a human price override.
        if not Rec.IsTemporary() and (xRec.Status in [xRec.Status::InterventionRequired, xRec.Status::Failed]) and (Rec.Status = Rec.Status::Queued) then
            Schedule(Rec);
    end;

    [EventSubscriber(ObjectType::Table, Database::"RFQ Agent Staging", 'OnBeforeModifyEvent', '', false, false)]
    local procedure LoadPriorStatus(var Rec: Record "RFQ Agent Staging"; var xRec: Record "RFQ Agent Staging"; RunTrigger: Boolean)
    begin
        // Programmatic Modify can supply the new record as xRec. Load the
        // persisted value before a potential requeue so the after-event sees
        // the actual transition, including calls from a bound action.
        if not Rec.IsTemporary() and (Rec.Status = Rec.Status::Queued) then
            xRec.Get(Rec."Entry No.");
    end;

    local procedure Schedule(Task: Record "RFQ Agent Staging")
    begin
        // Scheduling joins the original transaction. A rolled-back upload must
        // never notify Python, and a committed task must have a durable dispatch.
        TaskScheduler.CreateTask(Codeunit::"RFQ Webhook Dispatcher", Codeunit::"RFQ Webhook Error",
            true, CompanyName(), CurrentDateTime(), Task.RecordId());
    end;
}

// The scheduler sends a wake-up signal after the RFQ transaction commits.
codeunit 50302 "RFQ Webhook Dispatcher"
{
    TableNo = "RFQ Agent Staging";

    trigger OnRun()
    var
        Client: HttpClient;
        Body: HttpContent;
        Headers: HttpHeaders;
        Response: HttpResponseMessage;
        Payload: JsonObject;
        Serialized: Text;
    begin
        if Rec.Status <> Rec.Status::Queued then
            exit;
        Payload.Add('taskSystemId', Format(Rec.SystemId, 0, 4));
        Payload.Add('rfqTitle', Rec."RFQ Title");
        Payload.WriteTo(Serialized);
        Body.WriteFrom(Serialized);
        Body.GetHeaders(Headers);
        Headers.Remove('Content-Type');
        Headers.Add('Content-Type', 'application/json; charset=utf-8');
        // Release SQL before waiting on the loopback service. The worker reads
        // this committed company row and claims it using its OData ETag.
        Commit();
        if not Client.Post('http://127.0.0.1:8020/webhook/rfq-task', Body, Response) then
            Error('RFQ worker unreachable. Check port 8020 and extension HttpClient permission.');
        if not Response.IsSuccessStatusCode() then
            Error('RFQ worker returned HTTP %1.', Response.HttpStatusCode());
    end;
}

// Surface delivery problems on the queued review so the buyer can see them.
codeunit 50303 "RFQ Webhook Error"
{
    TableNo = "RFQ Agent Staging";

    trigger OnRun()
    begin
        Rec.LockTable();
        Rec.Get(Rec."Entry No.");
        // The worker might have claimed the task before the HTTP response was
        // lost. Leave newer workflow state intact on a dispatch failure.
        if (Rec.Status <> Rec.Status::Queued) or (Rec."Assessment Attempts" > 0) then
            exit;
        // The worker polls the durable queue even if the webhook was missed.
        Rec."Error Message" := CopyStr(GetLastErrorText(), 1, MaxStrLen(Rec."Error Message"));
        Rec.Modify(true);
    end;
}

