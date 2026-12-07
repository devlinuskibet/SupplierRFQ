// Persist the hand-off in the company database so a browser refresh never loses
// the source documents, review state or the link to the resulting purchase order.
enum 50300 "RFQ Agent Status"
{
    Extensible = false;
    value(0; Queued) { }
    value(1; Processing) { }
    value(2; InterventionRequired) { }
    value(3; PendingReview) { }
    value(4; Executed) { }
    value(5; Rejected) { }
    value(6; Failed) { }
}

// One company record follows the buyer's RFQ or copy review from intake to
// approval. The linked PO number identifies a completed review on retries.
table 50300 "RFQ Agent Staging"
{
    DataClassification = CustomerContent;

    fields
    {
        field(1; "Entry No."; BigInteger) { AutoIncrement = true; }
        field(2; "RFQ Title"; Text[150]) { }
        field(3; Status; Enum "RFQ Agent Status") { InitValue = Queued; }
        field(4; "Selected Vendor No."; Code[20]) { TableRelation = Vendor."No."; }
        field(5; "Confidence Score"; Decimal) { DecimalPlaces = 2 : 4; }
        field(6; "Has Price Alert"; Boolean) { }
        field(7; "Agent Reasoning"; Text[2048]) { }
        field(8; "Human Override Note"; Text[1024]) { }
        field(9; "Parsed Quotes JSON"; Blob) { }
        field(10; "Comparison Matrix JSON"; Blob) { }
        field(11; "Proposed PO JSON"; Blob) { }
        field(12; "Created PO No."; Code[20]) { Editable = false; }
        field(13; "Error Message"; Text[500]) { }
        field(14; "Source Purchase Order ID"; Guid) { Editable = false; }
        // Assessment timing survives a worker restart. The token identifies
        // the worker claim, and the cache preserves extracted evidence.
        field(15; "Assessment Attempts"; Integer) { MinValue = 0; }
        field(16; "Next Assessment At"; DateTime) { }
        field(17; "Assessment Lease Until"; DateTime) { }
        field(18; "Assessment Lease Token"; Guid) { }
        field(19; "Extraction Cache JSON"; Blob) { }
        field(20; "Submitted By"; Text[100]) { DataClassification = EndUserIdentifiableInformation; }
    }
    keys
    {
        key(PK; "Entry No.") { Clustered = true; }
        key(Queue; Status, "Next Assessment At", "Entry No.") { }
        key(Lease; Status, "Assessment Lease Until", "Entry No.") { }
    }

    // BC loads Blob columns lazily. Fetch just the requested column before reading
    // its UTF-8 stream. The API transports plain JSON text, including Unicode SKUs.
    procedure ReadBlobText(FieldNumber: Integer): Text
    var
        Input: InStream;
    begin
        case FieldNumber of
            FieldNo("Parsed Quotes JSON"):
                begin
                    CalcFields("Parsed Quotes JSON");
                    "Parsed Quotes JSON".CreateInStream(Input, TextEncoding::UTF8);
                end;
            FieldNo("Comparison Matrix JSON"):
                begin
                    CalcFields("Comparison Matrix JSON");
                    "Comparison Matrix JSON".CreateInStream(Input, TextEncoding::UTF8);
                end;
            FieldNo("Proposed PO JSON"):
                begin
                    CalcFields("Proposed PO JSON");
                    "Proposed PO JSON".CreateInStream(Input, TextEncoding::UTF8);
                end;
            FieldNo("Extraction Cache JSON"):
                begin
                    CalcFields("Extraction Cache JSON");
                    "Extraction Cache JSON".CreateInStream(Input, TextEncoding::UTF8);
                end;
            else
                Error('Unexpected RFQ document field.');
        end;
        // ReadText stops at a newline. CopyStream via BigText preserves pretty-printed JSON.
        exit(ReadStream(Input));
    end;

    local procedure ReadStream(var Input: InStream): Text
    var
        Contents: BigText;
        Value: Text;
    begin
        Contents.Read(Input);
        Contents.GetSubText(Value, 1);
        exit(Value);
    end;

    procedure WriteBlobText(FieldNumber: Integer; Value: Text)
    var
        Output: OutStream;
    begin
        // Replace the selected evidence or review document with a UTF-8 stream.
        case FieldNumber of
            FieldNo("Parsed Quotes JSON"):
                begin
                    Clear("Parsed Quotes JSON");
                    "Parsed Quotes JSON".CreateOutStream(Output, TextEncoding::UTF8);
                end;
            FieldNo("Comparison Matrix JSON"):
                begin
                    Clear("Comparison Matrix JSON");
                    "Comparison Matrix JSON".CreateOutStream(Output, TextEncoding::UTF8);
                end;
            FieldNo("Proposed PO JSON"):
                begin
                    Clear("Proposed PO JSON");
                    "Proposed PO JSON".CreateOutStream(Output, TextEncoding::UTF8);
                end;
            FieldNo("Extraction Cache JSON"):
                begin
                    Clear("Extraction Cache JSON");
                    "Extraction Cache JSON".CreateOutStream(Output, TextEncoding::UTF8);
                end;
            else
                Error('Unexpected RFQ document field.');
        end;
        Output.WriteText(Value);
    end;

    internal procedure ResetAssessment()
    begin
        // Requeue a reply or manual retry while retaining its uploaded evidence.
        "Assessment Attempts" := 0;
        "Next Assessment At" := 0DT;
        "Assessment Lease Until" := 0DT;
        Clear("Assessment Lease Token");
        Clear("Error Message");
        Status := Status::Queued;
    end;

    internal procedure PriceOverrideOnly(ComparisonText: Text): Boolean
    var
        Matrix: JsonObject;
        Issues: JsonArray;
        Member: JsonToken;
        PriceIssue: Label 'At least one price exceeds BC Last Direct Cost by more than 5%. A price override is required.', Locked = true;
    begin
        // A saved comparison with only the price alert can use its mapped offers
        // when an approver confirms the increase.
        if not "Has Price Alert" or not Matrix.ReadFrom(ComparisonText) then
            exit(false);
        if not Matrix.Get('issues', Member) or not Member.IsArray() then
            exit(false);
        Issues := Member.AsArray();
        if Issues.Count() <> 1 then
            exit(false);
        Issues.Get(0, Member);
        if not Member.IsValue() then
            exit(false);
        if Member.AsValue().IsNull() then
            exit(false);
        exit(Member.AsValue().AsText() = PriceIssue);
    end;

    // Bound actions and the monitor take the same SQL update lock. Comparing the
    // timestamp after the read prevents two reviewers approving different snapshots.
    procedure LockSnapshot(ExpectedVersion: BigInteger)
    var
        TaskId: Guid;
    begin
        TaskId := SystemId;
        LockTable();
        GetBySystemId(TaskId);
        if SystemRowVersion <> ExpectedVersion then
            Error('This RFQ changed. Refresh and review the current version.');
    end;
}

