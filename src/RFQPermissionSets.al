permissionset 50300 "RFQ MONITOR"
{
    Assignable = true;
    Caption = 'RFQ monitor and audit';
    Permissions =
        tabledata "RFQ Agent Staging" = R,
        tabledata "RFQ Audit Entry" = R,
        page "Supplier RFQ Agent Monitor" = X,
        page "Supplier RFQ Audit Entries" = X;
}

permissionset 50301 "RFQ APPROVE"
{
    Assignable = true;
    Caption = 'RFQ native approval';
    IncludedPermissionSets = "RFQ MONITOR";
    Permissions =
        tabledata "RFQ Agent Staging" = M,
        tabledata "RFQ Audit Entry" = i,
        codeunit "RFQ Audit" = X,
        codeunit "RFQ PO Proposal Executor" = X,
        codeunit "RFQ Purchase Order Copy" = X,
        codeunit "RFQ Agent Events" = X;
}

permissionset 50302 "RFQ PORTAL SERVICE"
{
    Assignable = true;
    Caption = 'RFQ portal service';
    IncludedPermissionSets = "RFQ APPROVE";
    Permissions =
        tabledata "RFQ Agent Staging" = I,
        page "RFQ Agent Task API" = X,
        page "RFQ Item Cost API" = X,
        page "RFQ Vendor API" = X,
        page "RFQ Purchase Order API" = X,
        page "RFQ Company Settings API" = X,
        page "RFQ Purchase Price API" = X,
        page "RFQ Item Unit of Measure API" = X,
        page "RFQ Currency Rate API" = X,
        page "RFQ Audit Entry API" = X,
        tabledata "Price List Line" = R,
        tabledata "Item Unit of Measure" = R,
        tabledata "Currency Exchange Rate" = R,
        tabledata "General Ledger Setup" = R,
        tabledata "VAT Posting Setup" = R,
        codeunit "RFQ Webhook Dispatcher" = X,
        codeunit "RFQ Webhook Error" = X;
}
