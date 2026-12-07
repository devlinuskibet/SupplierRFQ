// BC has an internal Quote No. for converted purchase quotes. Store the
// external supplier reference separately so BC's document lineage stays intact.
tableextension 50306 "RFQ Purchase Header" extends "Purchase Header"
{
    fields
    {
        field(50300; "Vendor Quote No."; Code[35])
        {
            Caption = 'Vendor Quote No.';
            DataClassification = CustomerContent;
        }
    }
}

