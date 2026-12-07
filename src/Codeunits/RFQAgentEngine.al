// The reviewer invokes this transaction explicitly. No worker identity or model
// tool can turn an assessment into a purchase order as part of analysis.
codeunit 50300 "RFQ PO Proposal Executor"
{
    procedure CreatePurchaseOrderFromStaging(var StagingRec: Record "RFQ Agent Staging")
    begin
        StagingRec.LockSnapshot(StagingRec.SystemRowVersion);
        CreateLockedPurchaseOrder(StagingRec, StagingRec.ReadBlobText(StagingRec.FieldNo("Proposed PO JSON")));
    end;

    [CommitBehavior(CommitBehavior::Error)]
    internal procedure CreateLockedPurchaseOrder(var StagingRec: Record "RFQ Agent Staging"; ProposalText: Text)
    var
        PurchaseHeader: Record "Purchase Header";
        OrderCopy: Codeunit "RFQ Purchase Order Copy";
    begin
        StagingRec.TestField(Status, StagingRec.Status::PendingReview);
        StagingRec.TestField("Created PO No.", '');
        if IsNullGuid(StagingRec."Source Purchase Order ID") then
            CreateQuotedOrder(StagingRec, ProposalText, PurchaseHeader)
        else
            OrderCopy.CopyReviewedOrder(StagingRec, PurchaseHeader);

        StagingRec."Created PO No." := PurchaseHeader."No.";
        StagingRec.Validate("Selected Vendor No.", PurchaseHeader."Buy-from Vendor No.");
        StagingRec.Status := StagingRec.Status::Executed;
        StagingRec.Modify(true);
    end;

    local procedure CreateQuotedOrder(var StagingRec: Record "RFQ Agent Staging"; ProposalText: Text; var PurchaseHeader: Record "Purchase Header")
    var
        Vendor: Record Vendor;
        Proposal: JsonObject;
        Lines: JsonArray;
        Line: JsonToken;
        VendorNo: Text;
        QuoteNo: Text;
        LineNo: Integer;
    begin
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
        if Lines.Count() = 0 then
            Error('The proposal needs at least one item line.');

        PurchaseHeader.Init();
        PurchaseHeader."Document Type" := PurchaseHeader."Document Type"::Order;
        PurchaseHeader.Insert(true);
        PurchaseHeader.Validate("Buy-from Vendor No.", Vendor."No.");
        // Comparisons use BC Last Direct Cost (LCY per base unit, excluding VAT).
        // Preserve the approved currency even if a vendor normally invoices in FCY.
        PurchaseHeader.Validate("Currency Code", '');
        PurchaseHeader.Validate("Prices Including VAT", false);
        PurchaseHeader.Validate("Vendor Quote No.", QuoteNo);
        PurchaseHeader.Modify(true);
        foreach Line in Lines do begin
            LineNo += 10000;
            InsertQuotedLine(PurchaseHeader, Line.AsObject(), LineNo);
        end;

    end;

    local procedure InsertQuotedLine(Header: Record "Purchase Header"; QuoteLine: JsonObject; LineNo: Integer)
    var
        PurchLine: Record "Purchase Line";
        Item: Record Item;
        ItemNo: Text;
        Qty: Decimal;
        Cost: Decimal;
    begin
        ItemNo := QuoteLine.GetText('itemNo');
        if StrLen(ItemNo) > MaxStrLen(Item."No.") then
            Error('Item number exceeds the BC field length.');
        Item.Get(ItemNo);
        Item.TestField(Blocked, false);
        Qty := QuoteLine.GetDecimal('quantity');
        Cost := QuoteLine.GetDecimal('unitCost');
        if (Qty <= 0) or (Cost < 0) then
            Error('Check quantity and quoted unit cost for %1.', ItemNo);
        PurchLine.Init();
        PurchLine."Document Type" := Header."Document Type";
        PurchLine."Document No." := Header."No.";
        PurchLine."Line No." := LineNo;
        PurchLine.Validate(Type, PurchLine.Type::Item);
        PurchLine.Validate("No.", Item."No.");
        PurchLine.Validate("Unit of Measure Code", Item."Base Unit of Measure");
        PurchLine.Validate(Quantity, Qty);
        // Item, UOM and quantity validation can invoke BC pricing. Apply the
        // approved net quote last so quantity breaks cannot replace that price.
        PurchLine.Validate("Line Discount %", 0);
        PurchLine.Validate("Direct Unit Cost", Cost);
        PurchLine.Insert(true);
    end;
}

codeunit 50301 "RFQ Agent Events"
{
    [EventSubscriber(ObjectType::Table, Database::"RFQ Agent Staging", 'OnAfterInsertEvent', '', false, false)]
    local procedure AfterInsert(var Rec: Record "RFQ Agent Staging"; RunTrigger: Boolean)
    begin
        if (not Rec.IsTemporary()) and (Rec.Status = Rec.Status::Queued) then
            Schedule(Rec);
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
        Payload.Add('parsedQuotesJson', Rec.ReadBlobText(Rec.FieldNo("Parsed Quotes JSON")));
        Payload.Add('humanOverrideNote', Rec."Human Override Note");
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

codeunit 50303 "RFQ Webhook Error"
{
    TableNo = "RFQ Agent Staging";

    trigger OnRun()
    var
        Failure: Text;
    begin
        Failure := GetLastErrorText();
        Rec.LockTable();
        Rec.Get(Rec."Entry No.");
        // The worker might have claimed the task before the HTTP response was
        // lost. Leave newer workflow state intact on a dispatch failure.
        if Rec.Status <> Rec.Status::Queued then
            exit;
        Rec.Status := Rec.Status::Failed;
        Rec."Error Message" := CopyStr(Failure, 1, MaxStrLen(Rec."Error Message"));
        Rec.Modify(true);
    end;
}

