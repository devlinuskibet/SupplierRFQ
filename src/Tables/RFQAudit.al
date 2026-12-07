// Each row records one workflow event and its link to an RFQ or purchase order.
table 50301 "RFQ Audit Entry"
{
    Caption = 'RFQ Audit Entry';
    DataClassification = CustomerContent;

    fields
    {
        field(1; "Entry No."; BigInteger) { AutoIncrement = true; }
        field(2; "RFQ ID"; Guid) { }
        field(3; "Event"; Text[30]) { }
        field(4; "Recorded At"; DateTime) { }
        field(5; "BC User"; Text[100]) { DataClassification = EndUserIdentifiableInformation; }
        field(6; "Portal Actor"; Text[100]) { DataClassification = EndUserIdentifiableInformation; }
        field(7; "Details"; Text[1024]) { }
        field(8; "Purchase Order No."; Code[20]) { }
        field(9; "RFQ Entry No."; BigInteger) { }
    }

    keys
    {
        key(PK; "Entry No.") { Clustered = true; }
        key(RFQ; "RFQ ID", "Entry No.") { }
    }
}

// Record events inside the BC operation that changes the workflow state.
codeunit 50305 "RFQ Audit"
{
    Permissions = tabledata "RFQ Audit Entry" = i;

    internal procedure RecordEvent(Task: Record "RFQ Agent Staging"; EventName: Text[30]; Actor: Text; Detail: Text)
    var
        Entry: Record "RFQ Audit Entry";
    begin
        Entry."RFQ ID" := Task.SystemId;
        Entry."RFQ Entry No." := Task."Entry No.";
        Entry."Event" := EventName;
        Entry."Recorded At" := CurrentDateTime();
        // The BC identity and the portal identity are separate. Native BC
        // actions identify the user through the BC session.
        Entry."BC User" := CopyStr(UserId(), 1, MaxStrLen(Entry."BC User"));
        Entry."Portal Actor" := CopyStr(Actor, 1, MaxStrLen(Entry."Portal Actor"));
        Entry."Details" := CopyStr(Detail, 1, MaxStrLen(Entry."Details"));
        Entry."Purchase Order No." := Task."Created PO No.";
        Entry.Insert(true);
    end;
}
