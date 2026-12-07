// Reorders run through Business Central's Copy Document logic. The review
// records the source document and line revisions before any order is created.
codeunit 50304 "RFQ Purchase Order Copy"
{
    internal procedure CreateReview(SourceOrder: Record "Purchase Header"; var Draft: Record "RFQ Agent Staging"; DraftId: Guid; PortalActor: Text)
    var
        Snapshot: Text;
    begin
        // The buyer selects an existing order. Save its lines and revisions
        // as a pending review for an approver.
        SourceOrder.TestField("Document Type", SourceOrder."Document Type"::Order);
        SourceOrder.TestField("Buy-from Vendor No.");
        Snapshot := BuildSnapshot(SourceOrder, false);

        Draft.Init();
        Draft.SystemId := DraftId;
        Draft."Submitted By" := CopyStr(PortalActor, 1, MaxStrLen(Draft."Submitted By"));
        Draft."RFQ Title" := CopyStr(StrSubstNo('Copy purchase order %1', SourceOrder."No."), 1, MaxStrLen(Draft."RFQ Title"));
        Draft."Source Purchase Order ID" := SourceOrder.SystemId;
        Draft.Validate("Selected Vendor No.", SourceOrder."Buy-from Vendor No.");
        Draft.Status := Draft.Status::PendingReview;
        Draft.WriteBlobText(Draft.FieldNo("Proposed PO JSON"), Snapshot);
        Draft.Insert(true, true);
    end;

    internal procedure CopyReviewedOrder(var Draft: Record "RFQ Agent Staging"; var NewOrder: Record "Purchase Header")
    var
        SourceOrder: Record "Purchase Header";
        NewLines: Record "Purchase Line";
        Vendor: Record Vendor;
        CopyDocument: Codeunit "Copy Document Mgt.";
        Snapshot: JsonObject;
        SourceLines: JsonArray;
        ReviewedText: Text;
        NewOrderNo: Code[20];
    begin
        // Lock the reviewed source while the native copy reads it. Compare
        // both the header and every line revision, including lines added or
        // removed since the review was staged.
        SourceOrder.ReadIsolation(IsolationLevel::UpdLock);
        SourceOrder.GetBySystemId(Draft."Source Purchase Order ID");
        SourceOrder.TestField("Document Type", SourceOrder."Document Type"::Order);
        ReviewedText := Draft.ReadBlobText(Draft.FieldNo("Proposed PO JSON"));
        if BuildSnapshot(SourceOrder, true) <> ReviewedText then
            Error('The source order changed. Create a new review from the purchase order list.');
        Snapshot.ReadFrom(ReviewedText);
        SourceLines := Snapshot.GetArray('lines');
        Vendor.Get(SourceOrder."Buy-from Vendor No.");
        Vendor.TestField(Blocked, Vendor.Blocked::" ");

        NewOrder.Init();
        NewOrder."Document Type" := NewOrder."Document Type"::Order;
        NewOrder.Insert(true);
        NewOrderNo := NewOrder."No.";
        // Include the source header and retain negotiated line amounts.
        // BC creates its own line numbers and resets receipt/invoice state.
        CopyDocument.SetProperties(true, false, false, false, true, false, false);
        CopyDocument.SetHideProcessWindow(true);
        CopyDocument.CopyPurchDoc(Enum::"Purchase Document Type From"::Order, SourceOrder."No.", NewOrder, true);

        NewOrder.Get(NewOrder."Document Type"::Order, NewOrderNo);
        NewOrder.TestField(Status, NewOrder.Status::Open);
        NewOrder.TestField("Buy-from Vendor No.", SourceOrder."Buy-from Vendor No.");
        NewOrder.TestField("Currency Code", SourceOrder."Currency Code");
        NewOrder.TestField("Prices Including VAT", SourceOrder."Prices Including VAT");
        FilterOrderLines(NewLines, NewOrder);
        if NewLines.Count() <> SourceLines.Count() then
            Error('Business Central did not copy every reviewed line. Review the source order before trying again.');

        // A fresh order needs its own supplier references. Leave the trace
        // to the source on the staging record instead of reusing old IDs.
        Clear(NewOrder."Vendor Quote No.");
        Clear(NewOrder."Vendor Order No.");
        NewOrder.Modify(true);
    end;

    local procedure BuildSnapshot(SourceOrder: Record "Purchase Header"; LockLines: Boolean): Text
    var
        Line: Record "Purchase Line";
        HeaderJSON: JsonObject;
        LineJSON: JsonObject;
        LinesJSON: JsonArray;
        Result: Text;
    begin
        // Use the same snapshot for portal display and for the revision check
        // immediately before copying the source.
        FilterOrderLines(Line, SourceOrder);
        if LockLines then
            Line.ReadIsolation(IsolationLevel::UpdLock);
        if not Line.FindSet() then
            Error('This purchase order has no lines to copy.');
        repeat
            Clear(LineJSON);
            LineJSON.Add('lineNo', Line."Line No.");
            LineJSON.Add('type', Format(Line.Type));
            LineJSON.Add('no', Line."No.");
            LineJSON.Add('description', Line.Description);
            LineJSON.Add('locationCode', Line."Location Code");
            LineJSON.Add('quantity', Line.Quantity);
            LineJSON.Add('unitOfMeasure', Line."Unit of Measure Code");
            LineJSON.Add('unitCost', Line."Direct Unit Cost");
            LineJSON.Add('lineDiscountPercent', Line."Line Discount %");
            LineJSON.Add('revision', Format(Line.SystemRowVersion, 0, 9));
            LinesJSON.Add(LineJSON);
        until Line.Next() = 0;

        HeaderJSON.Add('sourceOrderNo', SourceOrder."No.");
        HeaderJSON.Add('vendorNo', SourceOrder."Buy-from Vendor No.");
        HeaderJSON.Add('vendorName', SourceOrder."Buy-from Vendor Name");
        HeaderJSON.Add('currencyCode', SourceOrder."Currency Code");
        HeaderJSON.Add('pricesIncludingVat', SourceOrder."Prices Including VAT");
        HeaderJSON.Add('revision', Format(SourceOrder.SystemRowVersion, 0, 9));
        HeaderJSON.Add('lines', LinesJSON);
        HeaderJSON.WriteTo(Result);
        exit(Result);
    end;

    local procedure FilterOrderLines(var Line: Record "Purchase Line"; Header: Record "Purchase Header")
    begin
        // Match both key fields because other document types can reuse a number.
        Line.SetRange("Document Type", Header."Document Type");
        Line.SetRange("Document No.", Header."No.");
    end;
}
