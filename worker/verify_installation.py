"""Check the installed BC extension and the worker's company permissions."""

from worker.bc import BCError, BusinessCentral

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
    for entity, fields in REQUIRED_ENTITIES.items():
        try:
            bc.list(entity, **{"$top": 1, "$select": fields})
        except BCError as error:
            raise SystemExit(f"{entity} failed with BC HTTP {error.status}. {error}") from error


def main():
    bc = BusinessCentral()
    verify(bc)
    print(f"RFQ extension API and company read permissions verified for {bc.company_id()}.")


if __name__ == "__main__":
    main()
