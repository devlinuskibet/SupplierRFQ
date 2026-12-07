// rfqCompanySettings tells the worker the company currency for Last Direct
// Cost comparisons and the BC session work date for effective prices and rates.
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

