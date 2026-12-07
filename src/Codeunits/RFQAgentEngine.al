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
