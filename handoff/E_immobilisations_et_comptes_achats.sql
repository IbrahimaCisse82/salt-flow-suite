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
