// BC users open this list from Tell Me to review activity across the company.
page 50309 "Supplier RFQ Audit Entries"
{
    PageType = List;
    ApplicationArea = All;
    UsageCategory = History;
    SourceTable = "RFQ Audit Entry";
    SourceTableView = sorting("Entry No.") order(descending);
    Editable = false;

    layout
    {
        area(content)
        {
            repeater(Events)
            {
                field(RecordedAt; Rec."Recorded At") { }
                field(RFQNo; Rec."RFQ Entry No.") { }
                field(EventName; Rec."Event") { }
                field(PortalActor; Rec."Portal Actor") { }
                field(BusinessCentralUser; Rec."BC User") { }
                field(PurchaseOrderNo; Rec."Purchase Order No.") { }
                field(Details; Rec.Details) { }
            }
        }
    }
}

// rfqAuditEntries is the read-only source for the selected RFQ's portal history.
page 50310 "RFQ Audit Entry API"
{
    PageType = API;
    APIPublisher = 'customSolutions';
    APIGroup = 'procurement';
    APIVersion = 'v1.0';
    EntityName = 'rfqAuditEntry';
    EntitySetName = 'rfqAuditEntries';
    SourceTable = "RFQ Audit Entry";
    ODataKeyFields = SystemId;
    Editable = false;

    layout
    {
        area(content)
        {
            repeater(Events)
            {
                field(id; Rec.SystemId) { }
                field(entryNo; Rec."Entry No.") { }
                field(rfqId; Rec."RFQ ID") { }
                field(recordedAt; Rec."Recorded At") { }
                field(eventName; Rec."Event") { }
                field(portalActor; Rec."Portal Actor") { }
                field(businessCentralUser; Rec."BC User") { }
                field(purchaseOrderNo; Rec."Purchase Order No.") { }
                field(details; Rec.Details) { }
            }
        }
    }
}
