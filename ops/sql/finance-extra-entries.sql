-- Entradas extras: valores recebidos, independentes de despesas e vendas.
CREATE TABLE public.bryx_finance_entries (
 user_id uuid NOT NULL DEFAULT auth.uid() REFERENCES auth.users(id),
 id uuid NOT NULL DEFAULT gen_random_uuid(),
 date date NOT NULL,
 description text NOT NULL CHECK (length(btrim(description)) BETWEEN 1 AND 200),
 value numeric(14,2) NOT NULL CHECK (value > 0 AND value < 1000000000000),
 notes text NOT NULL DEFAULT '' CHECK (length(notes) <= 2000),
 created_at timestamptz NOT NULL DEFAULT now(),
 PRIMARY KEY (user_id,id)
);
CREATE INDEX bryx_finance_entries_owner_date ON public.bryx_finance_entries(user_id,date DESC,id);
ALTER TABLE public.bryx_finance_entries ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON public.bryx_finance_entries FROM PUBLIC,anon,authenticated;
GRANT SELECT,INSERT,UPDATE,DELETE ON public.bryx_finance_entries TO authenticated;
GRANT ALL ON public.bryx_finance_entries TO service_role;
CREATE POLICY bryx_finance_entries_owner ON public.bryx_finance_entries
 FOR ALL TO authenticated
 USING (
  user_id=(SELECT auth.uid()) AND EXISTS (
   SELECT 1 FROM public.bryx_memberships m WHERE m.user_id=(SELECT auth.uid()) AND m.active
  )
 )
 WITH CHECK (
  user_id=(SELECT auth.uid()) AND EXISTS (
   SELECT 1 FROM public.bryx_memberships m WHERE m.user_id=(SELECT auth.uid()) AND m.active
  )
 );
COMMENT ON TABLE public.bryx_finance_entries IS 'Entradas extras recebidas no Financeiro. Não compõem comissões, saques, receita de pedidos ou métricas de Ads.';
NOTIFY pgrst,'reload schema';
