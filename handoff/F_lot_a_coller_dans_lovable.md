# LOT F — à coller dans le chat Lovable (projet g-suitesel)

Applique exactement les 2 parties ci-dessous, sans toucher à autre chose. Adapte les patchs au code actuel s'ils ne s'appliquent pas à la ligne près. Résume en 5 lignes.

## Partie 1 — Base de données (migration)

```sql
-- E. Achats : respecter le type d'achat et le compte choisi ; créer la fiche d'immobilisation
-- Constat (recette du 26/12/2026, BC-2026-00004, motopompe 300 000 HT, type « Immobilisation », compte 241) :
--   l'écriture générée était 605 D / 4452 D / 401 C (charge) au lieu de 241 D / 4451 D / 401 C,
--   et aucune fiche fixed_assets ni plan d'amortissement n'était créé.
-- Cause : trg_acc_purchase_received codait en dur 602/605 et 4452.
-- À appliquer par un administrateur (DDL). Les écritures déjà passées (ledger immuable) se corrigent par OD.
CREATE OR REPLACE FUNCTION public.trg_acc_purchase_received()
 RETURNS trigger LANGUAGE plpgsql SECURITY DEFINER SET search_path TO 'public'
AS $function$
DECLARE _ht NUMERIC; _tva NUMERIC; _ttc NUMERIC; _lines JSONB; _has_stock BOOLEAN;
        _immo BOOLEAN; _acct text; _lbl text; _tva_acct text; _tva_lbl text; _asset uuid;
BEGIN
  IF NEW.status NOT IN ('received','partially_received') THEN RETURN NEW; END IF;
  IF TG_OP = 'UPDATE' AND OLD.status IN ('received','partially_received') THEN RETURN NEW; END IF;
  _ttc := COALESCE(NEW.total_amount, 0);
  _tva := COALESCE(NEW.tva_amount, NEW.tax_amount, 0);
  _ht  := COALESCE(NULLIF(NEW.amount_ht, 0), _ttc - _tva);
  IF _ttc <= 0 THEN RETURN NEW; END IF;
  _immo := COALESCE(NEW.purchase_type,'charge') = 'immobilisation';
  SELECT EXISTS (SELECT 1 FROM public.purchase_order_items
                 WHERE purchase_order_id = NEW.id AND inventory_item_id IS NOT NULL) INTO _has_stock;

  IF _immo THEN
    _acct := COALESCE(NULLIF(NEW.charge_account_number,''), '241');
    _lbl  := 'Immobilisation ' || NEW.order_number;
    _tva_acct := '4451'; _tva_lbl := 'TVA récupérable sur immobilisations';
  ELSE
    _acct := COALESCE(NULLIF(NEW.charge_account_number,''), CASE WHEN _has_stock THEN '602' ELSE '605' END);
    _lbl  := CASE WHEN _has_stock THEN 'Achats de matières premières et fournitures liées' ELSE 'Autres achats' END;
    _tva_acct := '4452'; _tva_lbl := 'TVA récupérable sur achats';
  END IF;

  _lines := jsonb_build_array(jsonb_build_object('account',_acct,'label',_lbl,'debit',_ht,'credit',0));
  IF _tva > 0 THEN
    _lines := _lines || jsonb_build_array(jsonb_build_object('account',_tva_acct,'label',_tva_lbl,'debit',_tva,'credit',0));
  END IF;
  _lines := _lines || jsonb_build_array(jsonb_build_object('account','401','label','Fournisseurs','debit',0,'credit',_ttc));
  PERFORM public.post_accounting_entry(NEW.tenant_id,
    CASE WHEN _immo THEN 'purchase_received_asset' WHEN _has_stock THEN 'purchase_received_stock' ELSE 'purchase_received_service' END,
    COALESCE(NEW.delivery_date, NEW.order_date),'AC',
    'Achat ' || COALESCE(NEW.order_number,''),'purchase_orders',NEW.id,_lines,'achat');

  IF _immo AND NOT EXISTS (SELECT 1 FROM public.fixed_assets WHERE purchase_order_id = NEW.id) THEN
    INSERT INTO public.fixed_assets (tenant_id, purchase_order_id, asset_name, asset_category, account_number,
           acquisition_date, commissioning_date, acquisition_cost, useful_life_years, depreciation_method, net_book_value)
    VALUES (NEW.tenant_id, NEW.id, 'Immobilisation ' || NEW.order_number,
            CASE WHEN _acct = '231' THEN 'batiments' WHEN _acct LIKE '241%' THEN 'materiel_outillage'
                 WHEN _acct LIKE '244%' THEN 'materiel_transport' WHEN _acct LIKE '245%' THEN 'materiel_bureau' ELSE 'autres' END,
            _acct, COALESCE(NEW.order_date, CURRENT_DATE), COALESCE(NEW.commissioning_date, NEW.order_date),
            _ht, COALESCE(NEW.useful_life_years,5), COALESCE(NEW.depreciation_method,'lineaire'), _ht)
    RETURNING id INTO _asset;
    PERFORM public.generate_depreciation_schedule(_asset);
  END IF;
  RETURN NEW;
END; $function$;
```

## Partie 2 — Front (patchs)

```diff
diff --git a/src/components/Accounting/PurchasePaymentsTab.tsx b/src/components/Accounting/PurchasePaymentsTab.tsx
index ea9736b..c0e1917 100644
--- a/src/components/Accounting/PurchasePaymentsTab.tsx
+++ b/src/components/Accounting/PurchasePaymentsTab.tsx
@@ -20,14 +20,23 @@
    const [paymentDialogOpen, setPaymentDialogOpen] = useState(false);
    const [detailsDialogOpen, setDetailsDialogOpen] = useState(false);
    const [activeTab, setActiveTab] = useState("to_pay");
+
+  // Une commande est payable tant qu'il reste un solde, y compris après réception
+  const PAYABLE_STATUSES = ["approved", "partially_paid", "partially_received", "received", "paid"];
+  const remainingOf = (o: { total_amount?: number | null; total_paid?: number | null }) =>
+    (o.total_amount || 0) - (o.total_paid || 0);
+  const isPayable = (o: { status: string; total_amount?: number | null; total_paid?: number | null }) =>
+    PAYABLE_STATUSES.includes(o.status) && remainingOf(o) > 0.005;
+  const isSettled = (o: { status: string; total_amount?: number | null; total_paid?: number | null }) =>
+    ["paid", "partially_received", "received"].includes(o.status) && (o.total_amount || 0) > 0 && remainingOf(o) <= 0.005;
  
    // Filtrer les commandes selon l'onglet
    const filteredOrders = purchaseOrders?.filter(order => {
      if (activeTab === "to_pay") {
-       return ["approved", "partially_paid"].includes(order.status);
+       return isPayable(order);
      }
      if (activeTab === "paid") {
-       return ["paid", "partially_received", "received"].includes(order.status);
+       return isSettled(order);
      }
      if (activeTab === "refunds") {
        // Commandes modifiées avec moins à payer
@@ -38,9 +47,9 @@
    }) || [];
  
    // Statistiques
-   const toPayCount = purchaseOrders?.filter(o => ["approved", "partially_paid"].includes(o.status)).length || 0;
+   const toPayCount = purchaseOrders?.filter(o => isPayable(o)).length || 0;
    const totalToPay = purchaseOrders
-     ?.filter(o => ["approved", "partially_paid"].includes(o.status))
+     ?.filter(o => isPayable(o))
      .reduce((sum, o) => sum + ((o.total_amount || 0) - (o.total_paid || 0)), 0) || 0;
  
    const handleOpenPayment = (order: PurchaseOrderWithSupplier) => {
diff --git a/src/hooks/useProductionRecords.ts b/src/hooks/useProductionRecords.ts
index 59b4be1..ea10f43 100644
--- a/src/hooks/useProductionRecords.ts
+++ b/src/hooks/useProductionRecords.ts
@@ -16,6 +16,8 @@ export interface CreateProductionRecordInput {
   team_id?: string | null;
   status?: string | null;
   warehouse_id?: string | null;
+  /** Coût de revient (FCFA/t) : valorise le stock (CMP) et déclenche l'écriture 361/736 */
+  cost_per_ton?: number | string | null;
 }
 
 export const useProductionRecords = () => {
@@ -53,6 +55,7 @@ export const useCreateProductionRecord = () => {
       }
 
       const quantity = ensureNumber(input.quantity);
+      const costPerTon = Math.max(0, Number(input.cost_per_ton ?? 0) || 0);
       if (!quantity || quantity <= 0) {
         throw new Error("La quantité doit être supérieure à 0");
       }
@@ -151,6 +154,8 @@ export const useCreateProductionRecord = () => {
             team_id: input.team_id ?? null,
             status: cleanString(input.status ?? undefined) || 'completed',
             warehouse_id: input.warehouse_id ?? null,
+            cost_per_ton: costPerTon,
+            estimated_value: Math.round(costPerTon * quantity),
           })
           .select()
           .single();
@@ -198,7 +203,7 @@ export const useCreateProductionRecord = () => {
           itemId: inventoryItemId,
           quantity: quantity,
           movementType: 'entry',
-          unitCost: 0,
+          unitCost: costPerTon,
           warehouseTo: input.warehouse_id ?? undefined,
           referenceType: 'production',
           referenceId: record.id,
@@ -224,6 +229,8 @@ export const useCreateProductionRecord = () => {
           team_id: input.team_id ?? null,
           status: cleanString(input.status ?? undefined) || 'completed',
           warehouse_id: input.warehouse_id ?? null,
+          cost_per_ton: costPerTon,
+          estimated_value: Math.round(costPerTon * quantity),
         })
         .select()
         .single();
diff --git a/src/pages/Commercial.tsx b/src/pages/Commercial.tsx
index 4f5112f..ebf1678 100644
--- a/src/pages/Commercial.tsx
+++ b/src/pages/Commercial.tsx
@@ -257,8 +257,25 @@ const Commercial = () => {
 
   const handleMarkDelivered = async (saleId: string) => {
     try {
+      // Contrôle de valorisation : sans coût (CMP ou coût unitaire), aucune écriture de coût des ventes (736/361) n'est générée.
+      const { data: unvalued } = await supabase
+        .from("sale_items")
+        .select("inventory_items!inner(name, cmp, unit_cost)")
+        .eq("sale_id", saleId)
+        .is("deleted_at", null);
+      const missingCost = (unvalued ?? [])
+        .map((r: any) => r.inventory_items)
+        .filter((i: any) => i && !Number(i.cmp) && !Number(i.unit_cost))
+        .map((i: any) => i.name);
       await updateSale({ id: saleId, sale_status: "completed" });
       toast({ title: "Livraison confirmée", description: "Le stock a été déduit définitivement de l'entrepôt" });
+      if (missingCost.length > 0) {
+        toast({
+          title: "Coût des ventes non comptabilisé",
+          description: `Aucun coût unitaire n'est renseigné pour : ${[...new Set(missingCost)].join(", ")}. Valorisez cet article (Stocks) pour que le coût des ventes et la valeur du stock soient justes.`,
+          variant: "destructive",
+        });
+      }
       queryClient.invalidateQueries({ queryKey: ["sales"] });
       queryClient.invalidateQueries({ queryKey: ["inventory-items"] });
       queryClient.invalidateQueries({ queryKey: ["stock-stats"] });
diff --git a/src/pages/Comptabilite.tsx b/src/pages/Comptabilite.tsx
index 4e921a1..08457f3 100644
--- a/src/pages/Comptabilite.tsx
+++ b/src/pages/Comptabilite.tsx
@@ -1252,7 +1252,7 @@ const Comptabilite = () => {
                             <div className="flex items-center justify-between">
                               <div>
                                 <p className="font-semibold">{invoice.clientName}</p>
-                                <p className="text-sm text-muted-foreground">Facture {invoice.id} - {invoice.invoiceDate}</p>
+                                <p className="text-sm text-muted-foreground">Facture {invoice.invoiceNumber} - {invoice.invoiceDate}</p>
                               </div>
                             </div>
                             <div className="grid grid-cols-4 gap-4 text-sm">
@@ -1305,7 +1305,7 @@ const Comptabilite = () => {
                             <div className="flex items-center justify-between">
                               <div>
                                 <p className="font-semibold">{invoice.clientName}</p>
-                                <p className="text-sm text-muted-foreground">Facture {invoice.id} - {invoice.invoiceDate}</p>
+                                <p className="text-sm text-muted-foreground">Facture {invoice.invoiceNumber} - {invoice.invoiceDate}</p>
                               </div>
                             </div>
                             <div className="grid grid-cols-4 gap-4 text-sm">
@@ -1898,7 +1898,7 @@ const Comptabilite = () => {
                   <div className="p-4 bg-muted/30 rounded-lg">
                     <p className="text-sm text-muted-foreground">Client</p>
                     <p className="font-semibold text-lg">{selectedInvoice.clientName}</p>
-                    <p className="text-xs text-muted-foreground mt-1">Facture {selectedInvoice.id}</p>
+                    <p className="text-xs text-muted-foreground mt-1">Facture {selectedInvoice.invoiceNumber}</p>
                   </div>
 
                   <div className="grid grid-cols-2 gap-4 p-4 bg-primary/10 rounded-lg">
diff --git a/src/pages/Production.tsx b/src/pages/Production.tsx
index 561d7dc..1a82fdd 100644
--- a/src/pages/Production.tsx
+++ b/src/pages/Production.tsx
@@ -57,6 +57,7 @@ import { useBassins } from "@/hooks/useBassins";
 import { useTeams } from "@/hooks/useTeams";
 import { useInventoryItems } from "@/hooks/useInventoryItems";
 import { useQuery } from "@tanstack/react-query";
+import { CostPerTonCalculator } from "@/components/Analytics/CostPerTonCalculator";
 import { supabase } from "@/integrations/supabase/client";
 import { Skeleton } from "@/components/ui/skeleton";
 
@@ -74,7 +75,8 @@ const Production = () => {
     quality: "",
     team: "",
     status: "completed",
-    warehouse: ""
+    warehouse: "",
+    costPerTon: ""
   });
 
   // Fetch data from database
@@ -91,6 +93,21 @@ const Production = () => {
       setFormData(prev => ({ ...prev, team: recolteTeam.id }));
     }
   }, [recolteTeam?.id]);
+  // Dernier coût de revient calculé (validé de préférence) : proposé par défaut à la récolte
+  const { data: suggestedCost = 0 } = useQuery({
+    queryKey: ['suggested-cost-per-ton'],
+    queryFn: async () => {
+      const { data } = await (supabase as any)
+        .from('cost_per_ton')
+        .select('cout_par_tonne, status, created_at')
+        .gt('cout_par_tonne', 0)
+        .order('created_at', { ascending: false })
+        .limit(10);
+      const rows = (data || []) as any[];
+      const pick = rows.find(r => r.status === 'validated') || rows[0];
+      return Number(pick?.cout_par_tonne || 0);
+    },
+  });
   const { qualityTests, isLoading: qualityLoading } = useQualityTests();
   const { certificates, isLoading: certificatesLoading } = useQualityCertificates();
 
@@ -171,6 +188,7 @@ const Production = () => {
         team_id: formData.team || null,
         status: formData.status || 'completed',
         warehouse_id: formData.warehouse || null,
+        cost_per_ton: formData.costPerTon !== "" ? Number(formData.costPerTon) : suggestedCost,
       });
 
       setIsDialogOpen(false);
@@ -183,6 +201,7 @@ const Production = () => {
         team: "",
         status: "completed",
         warehouse: "",
+        costPerTon: "",
       });
     } catch (error: any) {
       // onError in the mutation already shows a toast, so we don't duplicate
@@ -273,6 +292,24 @@ const Production = () => {
                   />
                 </div>
 
+                <div className="space-y-2">
+                  <Label htmlFor="costPerTon">Coût de revient (FCFA / tonne)</Label>
+                  <Input
+                    id="costPerTon"
+                    type="number"
+                    min="0"
+                    step="1"
+                    value={formData.costPerTon}
+                    onChange={(e) => setFormData({...formData, costPerTon: e.target.value})}
+                    placeholder={suggestedCost > 0 ? `Dernier coût de revient : ${suggestedCost}` : "Ex: 12000"}
+                  />
+                  <p className="text-xs text-muted-foreground">
+                    {suggestedCost > 0
+                      ? "Laissé vide, le dernier coût de revient calculé est appliqué."
+                      : "Aucun coût de revient calculé : sans valeur, le stock entre à 0 et le coût des ventes n'est pas comptabilisé."}
+                  </p>
+                </div>
+
                 <div className="space-y-2">
                   <Label htmlFor="type">Type de sel</Label>
                   <Select 
@@ -363,6 +400,7 @@ const Production = () => {
               <TabsTrigger value="production">Production</TabsTrigger>
               <TabsTrigger value="quality">Qualité</TabsTrigger>
               <TabsTrigger value="traceability">Traçabilité</TabsTrigger>
+              <TabsTrigger value="cost">Coût de revient</TabsTrigger>
             </TabsList>
 
             <TabsContent value="production" className="space-y-6">
@@ -652,6 +690,10 @@ const Production = () => {
               </div>
             </TabsContent>
 
+            <TabsContent value="cost" className="space-y-6">
+              <CostPerTonCalculator />
+            </TabsContent>
+
             <TabsContent value="traceability" className="space-y-6">
               <TraceabilityView />
             </TabsContent>
```
