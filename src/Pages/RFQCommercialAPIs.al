// rfqPurchasePrices supplies active item purchase agreements to the worker.
// The worker applies the vendor, date and quantity terms during comparison.
page 50306 "RFQ Purchase Price API"
{
    PageType = API;
    APIPublisher = 'customSolutions';
    APIGroup = 'procurement';
    APIVersion = 'v1.0';
    EntityName = 'rfqPurchasePrice';
    EntitySetName = 'rfqPurchasePrices';
    SourceTable = "Price List Line";
    SourceTableView = where("Price Type" = const(Purchase), Status = const(Active), "Asset Type" = const(Item));
    ODataKeyFields = SystemId;
    Editable = false;

    layout
    {
        area(content)
        {
            repeater(Prices)
            {
                field(id; Rec.SystemId) { }
                field(priceListCode; Rec."Price List Code") { }
                field(sourceType; Rec."Source Type") { }
                field(sourceNo; Rec."Source No.") { }
                field(itemNo; Rec."Asset No.") { }
                field(variantCode; Rec."Variant Code") { }
                field(unitOfMeasureCode; Rec."Unit of Measure Code") { }
                field(currencyCode; Rec."Currency Code") { }
                field(minimumQuantity; Rec."Minimum Quantity") { }
                field(startingDate; Rec."Starting Date") { }
                field(endingDate; Rec."Ending Date") { }
                field(unitCost; Rec."Direct Unit Cost") { }
                field(netUnitCost; NetUnitCost) { }
                field(canCompareUnitCost; CanCompareUnitCost) { }
                field(amountType; Rec."Amount Type") { }
                field(lineDiscountPct; Rec."Line Discount %") { }
                field(allowLineDiscount; Rec."Allow Line Disc.") { }
            }
        }
    }

    trigger OnAfterGetRecord()
    var
        VATPostingSetup: Record "VAT Posting Setup";
    begin
        // Supply a net benchmark when the agreement's VAT setup permits it.
        NetUnitCost := Rec."Direct Unit Cost";
        CanCompareUnitCost := not Rec."Price Includes VAT";
        if CanCompareUnitCost then
            exit;
        if not VATPostingSetup.Get(Rec."VAT Bus. Posting Gr. (Price)", Rec."VAT Prod. Posting Group") then
            exit;
        if VATPostingSetup."VAT %" < 0 then
            exit;
        NetUnitCost := NetUnitCost / (1 + VATPostingSetup."VAT %" / 100);
        CanCompareUnitCost := true;
    end;

    var
        NetUnitCost: Decimal;
        CanCompareUnitCost: Boolean;
}

// rfqItemUnitsOfMeasure lets the worker compare quotes for different pack sizes.
page 50307 "RFQ Item Unit of Measure API"
{
    PageType = API;
    APIPublisher = 'customSolutions';
    APIGroup = 'procurement';
    APIVersion = 'v1.0';
    EntityName = 'rfqItemUnitOfMeasure';
    EntitySetName = 'rfqItemUnitsOfMeasure';
    SourceTable = "Item Unit of Measure";
    ODataKeyFields = SystemId;
    Editable = false;

    layout
    {
        area(content)
        {
            repeater(Units)
            {
                field(id; Rec.SystemId) { }
                field(itemNo; Rec."Item No.") { }
                field(code; Rec.Code) { }
                field(quantityPerUnit; Rec."Qty. per Unit of Measure") { }
            }
        }
    }
}

// rfqCurrencyRates exposes the company-currency value of one foreign currency
// unit. The worker selects the rate in effect on the comparison date.
page 50308 "RFQ Currency Rate API"
{
    PageType = API;
    APIPublisher = 'customSolutions';
    APIGroup = 'procurement';
    APIVersion = 'v1.0';
    EntityName = 'rfqCurrencyRate';
    EntitySetName = 'rfqCurrencyRates';
    SourceTable = "Currency Exchange Rate";
    ODataKeyFields = SystemId;
    Editable = false;

    layout
    {
        area(content)
        {
            repeater(Rates)
            {
                field(id; Rec.SystemId) { }
                field(currencyCode; Rec."Currency Code") { }
                field(startingDate; Rec."Starting Date") { }
                field(localAmountPerUnit; AmountPerUnit) { }
            }
        }
    }

    trigger OnAfterGetRecord()
    begin
        // Use BC's exchange-rate calculation for the row's effective date.
        AmountPerUnit := 0;
        if Rec."Exchange Rate Amount" <> 0 then
            AmountPerUnit := Rec.ExchangeAmtFCYToLCY(Rec."Starting Date", Rec."Currency Code", 1, Rec.ExchangeRate(Rec."Starting Date", Rec."Currency Code"));
    end;

    var
        AmountPerUnit: Decimal;
}
