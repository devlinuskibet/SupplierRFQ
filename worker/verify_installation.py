"""Check the installed BC extension and the worker's company permissions."""

from worker.bc import BCError, BusinessCentral

# Select a few required fields from each route so the check catches an older
# extension or an account missing access without writing to the company.
REQUIRED_ENTITIES = {
    "rfqTasks": "id,reviewVersion,assessmentAttempts,leaseUntil,extractionCacheJson,submittedBy",
    "rfqCompanySettings": "id,localCurrencyCode,purchasingWorkDate",
    "rfqPurchaseOrders": "id,no",
    "rfqItems": "id,no,purchasingBlocked",
    "rfqVendors": "id,no",
    "rfqPurchasePrices": "id,sourceType,itemNo,amountType",
    "rfqItemUnitsOfMeasure": "id,itemNo,quantityPerUnit",
    "rfqCurrencyRates": "id,currencyCode,localAmountPerUnit",
    "rfqAuditEntries": "id,rfqId,eventName",
}


def verify(bc):
    """Probe the API shape and read permissions for the selected company."""
    for entity, fields in REQUIRED_ENTITIES.items():
        try:
            bc.list(entity, **{"$top": 1, "$select": fields})
        except BCError as error:
            raise SystemExit(f"{entity} failed with BC HTTP {error.status}. {error}") from error


def main():
    """Run the installation check with the same BC settings as the worker."""
    bc = BusinessCentral()
    verify(bc)
    print(f"RFQ extension API and company read permissions verified for {bc.company_id()}.")


if __name__ == "__main__":
    main()
