// Native fallback for purchasers already working in BC. Keep the list read-only
// so editing a status cell cannot bypass the executor's transaction and checks.
page 50304 "Supplier RFQ Agent Monitor"
{
    PageType = List;
    ApplicationArea = All;
    UsageCategory = Lists;
    SourceTable = "RFQ Agent Staging";
    SourceTableView = sorting("Entry No.") order(descending);
    Editable = false;

    layout
    {
        area(content)
        {
            repeater(Tasks)
            {
                field(EntryNo; Rec."Entry No.") { }
                field(Title; Rec."RFQ Title") { }
                field(Status; Rec."Status") { }
                field(VendorNo; Rec."Selected Vendor No.") { }
                field(Confidence; Rec."Confidence Score") { }
                field(Alert; Rec."Has Price Alert") { }
                field(Reasoning; Rec."Agent Reasoning") { }
                field(OverrideNote; Rec."Human Override Note") { }
                field(OrderNo; Rec."Created PO No.") { }
                field(Failure; Rec."Error Message") { }
                field(Parsed; Parsed) { Caption = 'Parsed Quotes JSON'; }
                field(Matrix; Matrix) { Caption = 'Comparison Matrix JSON'; }
                field(Proposal; Proposal) { Caption = 'Proposed PO JSON'; }
            }
        }
    }
    actions
    {
        area(processing)
        {
            action(Approve)
            {
                Caption = 'Approve & Create Purchase Order';
                Image = Approve;
                Enabled = Rec.Status = Rec.Status::PendingReview;
                trigger OnAction()
                var
                    Executor: Codeunit "RFQ PO Proposal Executor";
                begin
                    // Native approvers use the same locked PO executor as the portal.
                    Executor.CreatePurchaseOrderFromStaging(Rec);
                    CurrPage.Update(false);
                end;
            }
        }
    }
    var
        Parsed: Text;
        Matrix: Text;
        Proposal: Text;

    trigger OnAfterGetRecord()
    begin
        Parsed := Rec.ReadBlobText(Rec.FieldNo("Parsed Quotes JSON"));
        Matrix := Rec.ReadBlobText(Rec.FieldNo("Comparison Matrix JSON"));
        Proposal := Rec.ReadBlobText(Rec.FieldNo("Proposed PO JSON"));
    end;
}

