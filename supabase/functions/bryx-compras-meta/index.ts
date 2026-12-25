const graphUrl = 'https://graph.facebook.com/v26.0';
const table = 'bryx_meta_purchase_setups';
const publicFields = 'dataset_id,dataset_name,page_id,page_name,account_ids,confirmed_account_ids,dataset_readable,value_mode,active,deactivated_at,legacy_history';
const idPattern = /^\d{5,24}$/;
const accountId = value => String(value ?? '').replace(/^act_/i, '');
const shortName = value => typeof value === 'string' ? value.trim().slice(0, 120) : '';

class RequestError extends Error {
  constructor(status, message) {
    super(message);
    this.status = status;
  }
}

async function json(url, options = {}) {
  const response = await fetch(url, {
    ...options,
    cache: 'no-store',
    redirect: 'error',
    signal: AbortSignal.timeout(7000)
  });
  if (!response.ok) return null;
  return response.json();
}

async function lookup(datasetId, token) {
  const headers = { Authorization: 'Bearer ' + token };
  const get = path => json(graphUrl + path, { headers }).catch(() => null);
  const [dataset, shared] = await Promise.all([
    get('/' + datasetId + '?fields=id,name'),
    get('/' + datasetId + '/shared_accounts?fields=id,account_id&limit=100')
  ]);
  return {
    dataset_readable: String(dataset?.id ?? '') === datasetId,
    dataset_name: String(dataset?.id ?? '') === datasetId ? shortName(dataset.name) : '',
    confirmed_account_ids: (Array.isArray(shared?.data) ? shared.data : [])
      .map(row => accountId(row.account_id || row.id)).filter(id => idPattern.test(id))
  };
}

async function findLinkedPage(datasetId, capiToken, accounts) {
  const signal = AbortSignal.timeout(4500);
  const get = async (path, token) => {
    try {
      const response = await fetch(graphUrl + path, {
        headers: { Authorization: 'Bearer ' + token }, signal, redirect: 'error', cache: 'no-store'
      });
      return response.ok ? await response.json() : null;
    } catch {
      return null;
    }
  };
  const pagesByAccount = await Promise.all(accounts.filter(a =>
    idPattern.test(accountId(a?.id)) && typeof a?.token === 'string'
  ).slice(0, 6).map(async a => ({
    token: a.token,
    pages: (await get('/act_' + accountId(a.id) + '/promote_pages?fields=id,name&limit=30', a.token))?.data
  })));
  const candidates = new Map();
  for (const result of pagesByAccount) {
    for (const page of Array.isArray(result.pages) ? result.pages : []) {
      if (idPattern.test(page.id) && shortName(page.name) && !candidates.has(page.id)) {
        candidates.set(page.id, { name: shortName(page.name), token: result.token });
      }
    }
  }
  const matches = await Promise.all([...candidates.entries()].slice(0, 12).map(async ([id, page]) => {
    const path = '/' + id + '/dataset';
    const linked = await get(path, capiToken) || await get(path, page.token);
    return String(linked?.dataset_id ?? '') === datasetId ? { id, name: page.name } : null;
  }));
  const confirmed = matches.filter(Boolean);
  return confirmed.length === 1 ? confirmed[0] : null;
}

const responseHeaders = {
  'Cache-Control': 'no-store',
  'Content-Type': 'application/json',
  'Access-Control-Allow-Origin': '*',
  'Access-Control-Allow-Headers': 'authorization, apikey, content-type, x-client-info',
  'Access-Control-Allow-Methods': 'POST, OPTIONS'
};
const reply = (status, body) => new Response(JSON.stringify(body), { status, headers: responseHeaders });

async function handler(req) {
  if (req.method === 'OPTIONS') return new Response(null, { status: 204, headers: responseHeaders });
  if (req.method !== 'POST') return reply(405, { error: 'Utilize POST.' });

  try {
    const configUrl = Deno.env.get('SUPABASE_URL')?.replace(/\/$/, '');
    const key = Deno.env.get('SUPABASE_SERVICE_ROLE_KEY');
    if (!configUrl || !key) {
      throw new RequestError(503, 'Compras na Meta ainda precisa ser configurada no servidor.');
    }
    if (!/^Bearer [^\s]+$/.test(req.headers.get('Authorization') || '')) {
      throw new RequestError(401, 'Entre novamente no BRYX.');
    }
    const user = await json(configUrl + '/auth/v1/user', {
      headers: { apikey: key, Authorization: req.headers.get('Authorization') }
    });
    const userId = user?.id;
    if (!/^[a-f0-9-]{36}$/i.test(userId || '')) throw new RequestError(401, 'Entre novamente no BRYX.');

    const headers = { apikey: key, Authorization: 'Bearer ' + key, 'Content-Type': 'application/json' };
    const rest = (resource, params, options = {}) => json(
      configUrl + '/rest/v1/' + resource + '?' + new URLSearchParams(params),
      { ...options, headers: { ...headers, ...options.headers } }
    );
    const [member] = await rest('bryx_memberships', {
      select: 'operation_slug', user_id: 'eq.' + userId, active: 'eq.true', limit: '1'
    }) || [];
    if (!member) throw new RequestError(403, 'Sua operação não está ativa no BRYX.');

    const raw = await req.text();
    if (raw.length > 12000) throw new RequestError(413, 'Solicitação muito grande.');
    const input = JSON.parse(raw);
    if (!input || typeof input !== 'object') throw new RequestError(400, 'Solicitação inválida.');
    const { action, dataset_id: datasetId, page_id: pageId } = input;
    if (action === 'list') {
      const [links, summary] = await Promise.all([
        rest(table, { select: publicFields + ',active_from', user_id: 'eq.' + userId, order: 'active.desc,page_name.asc' }),
        rest('rpc/bryx_meta_purchase_today', {}, {
          method: 'POST', body: JSON.stringify({ p_user: userId, p_master: member.operation_slug === 'master' })
        }).catch(() => null)
      ]);
      if (!Array.isArray(links)) throw new RequestError(503, 'Não foi possível carregar os vínculos.');
      await Promise.all(links.map(async link => {
        const deliveries = await rest('bryx_meta_purchase_deliveries', {
          select: 'state,finished_at', user_id: 'eq.' + userId,
          page_id: 'eq.' + link.page_id, dataset_id: 'eq.' + link.dataset_id,
          order: 'claimed_at.desc', limit: '1'
        }).catch(() => null);
        link.delivery = deliveries?.[0] ?? null;
      }));
      return reply(200, { links, summary });
    }

    if (action === 'value_mode' || action === 'history' || action === 'active') {
      if (typeof pageId !== 'string' || !idPattern.test(pageId) ||
          typeof datasetId !== 'string' || !idPattern.test(datasetId)) {
        throw new RequestError(400, 'Confira o vínculo selecionado.');
      }
      const scope = { user_id: 'eq.' + userId, page_id: 'eq.' + pageId, dataset_id: 'eq.' + datasetId };
      if (action === 'active') {
        if (typeof input.active !== 'boolean') throw new RequestError(400, 'Escolha o status do vínculo.');
        const link = await rest('rpc/bryx_set_meta_purchase_active', {}, {
          method: 'POST', body: JSON.stringify({
            p_user: userId, p_page: pageId, p_dataset: datasetId, p_active: input.active
          })
        });
        if (!link?.page_id) throw new RequestError(404, 'Vínculo indisponível.');
        return reply(200, { link });
      }
      if (action === 'value_mode') {
        if (!['total', 'commission'].includes(input.value_mode)) {
          throw new RequestError(400, 'Escolha o valor enviado à Meta.');
        }
        const result = await rest(table, { ...scope, select: publicFields }, {
          method: 'PATCH', headers: { Prefer: 'return=representation' },
          body: JSON.stringify({ value_mode: input.value_mode })
        });
        if (!result?.length) throw new RequestError(404, 'Vínculo indisponível.');
        return reply(200, { link: result[0] });
      }

      const [link] = await rest(table, { ...scope, select: 'page_id,legacy_history', limit: '1' }) || [];
      if (!link) throw new RequestError(404, 'Vínculo indisponível.');
      const offset = input.offset ?? 0;
      const days = input.days ?? 7;
      const order = typeof input.order === 'string' ? input.order.trim().toLowerCase() : '';
      const state = input.state ?? 'all';
      if (!Number.isInteger(offset) || offset < 0 || offset > 10000 || ![0, 1, 7, 30].includes(days) ||
          !['all', 'sending', 'accepted', 'review'].includes(state) ||
          (order && !/^[a-z0-9_-]{1,80}$/.test(order))) {
        throw new RequestError(400, 'Confira os filtros do histórico.');
      }
      const legacy = link.legacy_history === true;
      const today = new Intl.DateTimeFormat('en-CA', { timeZone: 'America/Sao_Paulo' }).format(new Date());
      const since = new Date(Date.parse(today + 'T00:00:00-03:00') - (days - 1) * 86400000).toISOString();
      const records = await rest('bryx_meta_purchase_deliveries', {
        select: 'order_code,claimed_at,finished_at,state,sent_value,value_mode,reason,response_status',
        user_id: scope.user_id,
        ...(legacy ? { or: '(and(page_id.eq.' + pageId + ',dataset_id.eq.' + datasetId + '),and(page_id.is.null,dataset_id.is.null))' }
          : { page_id: scope.page_id, dataset_id: scope.dataset_id }),
        ...(days === 0 ? {} : { claimed_at: 'gte.' + since }),
        ...(order ? { order_code: 'eq.' + order } : {}),
        ...(state !== 'all' ? { state: 'eq.' + state } : {}),
        order: 'claimed_at.desc,event_id.desc', offset: String(offset), limit: '21'
      });
      if (!Array.isArray(records)) throw new RequestError(503, 'Não foi possível consultar os envios.');
      return reply(200, { records: records.slice(0, 20), more: records.length > 20 });
    }

    if (!['lookup', 'save'].includes(action) || typeof datasetId !== 'string' || !idPattern.test(datasetId)) {
      throw new RequestError(400, 'Confira o ID do conjunto de dados.');
    }
    const token = typeof input.token === 'string' ? input.token.trim() : '';
    if (token.length < 20 || token.length > 4096 || /\s/.test(token)) {
      throw new RequestError(400, 'Cole o token completo da API de Conversões.');
    }
    const setting = member.operation_slug + '_meta_accounts';
    const [record] = await rest('bh_settings', { key: 'eq.' + setting, select: 'value', limit: '1' }) || [];
    const savedAccounts = typeof record?.value === 'string' ? JSON.parse(record.value) : record?.value;
    const accounts = Array.isArray(savedAccounts) ? savedAccounts : [];
    if (action === 'lookup') {
      const [result, page] = await Promise.all([lookup(datasetId, token), findLinkedPage(datasetId, token, accounts)]);
      return reply(200, { ...result, page });
    }

    const pageName = shortName(input.page_name);
    const ids = Array.isArray(input.account_ids) ? [...new Set(input.account_ids)] : [];
    if (typeof pageId !== 'string' || !idPattern.test(pageId) || !pageName ||
        !ids.length || ids.length > 100 || ids.some(id => typeof id !== 'string' || !idPattern.test(id))) {
      throw new RequestError(400, 'Informe a Página e selecione pelo menos uma conta de anúncios.');
    }
    const allowed = new Set(accounts.map(row => accountId(row?.id)));
    if (ids.some(id => !allowed.has(id))) {
      throw new RequestError(403, 'Selecione apenas contas já conectadas à sua operação no BRYX.');
    }

    if (input.manual_confirmed !== true) {
      throw new RequestError(400, 'Confira a Página e as contas em Ativos conectados na Meta antes de salvar.');
    }
    if (input.value_mode !== undefined && !['total', 'commission'].includes(input.value_mode)) {
      throw new RequestError(400, 'Escolha o valor enviado à Meta.');
    }
    const meta = await lookup(datasetId, token);
    const row = {
      user_id: userId,
      page_id: pageId,
      page_name: pageName,
      dataset_id: datasetId,
      dataset_name: meta.dataset_name,
      dataset_readable: meta.dataset_readable,
      value_mode: input.value_mode,
      account_ids: ids,
      confirmed_account_ids: ids.filter(id => meta.confirmed_account_ids.includes(id))
    };
    const saved = await rest('rpc/bryx_save_meta_purchase_setup', {}, {
      method: 'POST',
      body: JSON.stringify({ p_setup: row, p_token: token })
    });
    if (!saved?.page_id) {
      throw new RequestError(409, 'Não foi possível salvar. Confira se o conjunto já está vinculado a outra Página.');
    }
    return reply(200, { link: saved });
  } catch (error) {
    if (error instanceof SyntaxError) return reply(400, { error: 'Solicitação inválida.' });
    if (error instanceof RequestError) return reply(error.status, { error: error.message });
    return reply(503, { error: 'Não foi possível concluir a operação. Tente novamente.' });
  }
}

Deno.serve(handler);
