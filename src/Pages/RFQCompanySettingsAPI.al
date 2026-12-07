// Last Direct Cost uses company-local currency. Read the setup before
// comparing quoted prices or setting currency on the approved order.
page 50305 "RFQ Company Settings API"
{
    PageType = API;
    APIPublisher = 'customSolutions';
    APIGroup = 'procurement';
    APIVersion = 'v1.0';
    EntityName = 'rfqCompanySetting';
    EntitySetName = 'rfqCompanySettings';
    SourceTable = "General Ledger Setup";
    ODataKeyFields = SystemId;
    Editable = false;

    layout
    {
        area(content)
        {
            field(id; Rec.SystemId) { }
            field(localCurrencyCode; Rec."LCY Code") { }
            field(purchasingWorkDate; PurchasingWorkDate) { }
        }
    }

    trigger OnAfterGetRecord()
    begin
        PurchasingWorkDate := WorkDate();
    end;

    var
        PurchasingWorkDate: Date;
}

