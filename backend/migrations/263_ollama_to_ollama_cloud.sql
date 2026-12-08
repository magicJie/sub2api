-- Migrate legacy private platform 'ollama' (introduced by 256_ollama_platform.sql)
-- to upstream official platform 'ollama_cloud' (sub2api v0.2.28 Option A cutover).
--
-- Execution & Atomicity:
--   - Executed in a single transaction by the startup migration runner (advisory lock)
--     or manually via: psql --single-transaction -v ON_ERROR_STOP=1 -f ...
--   - Acquires SHARE ROW EXCLUSIVE locks on touched tables to exclude concurrent
--     account/config writes during cutover.
--   - Compatible with expand_migrations.py (single DO block, idempotent no-op when
--     zero 'ollama' rows exist, safe on both brand-new empty DBs and upgraded DBs).
--   - Note on cutover window: run during maintenance/cutover window aligned with
--     deploying the v0.2.28+ binary (old binary expects platform='ollama', new binary
--     expects platform='ollama_cloud').
--
-- Behavior on migrated live accounts (accounts WHERE deleted_at IS NULL AND platform='ollama'):
--   1. Rename platform: 'ollama' -> 'ollama_cloud'.
--   2. Preserve extra.ollama_cloud_usage_auto_refresh and extra.ollama_cloud_usage_api_snapshot.
--   3. Backfill credentials.account_mode = 'ollama_credits' only when missing/blank.
--   4. Backfill credentials.api_protocol = 'chat_completions' only when missing/blank
--      (zero behavior drift for existing CC-forwarding accounts; newly created accounts
--      use upstream default 'adaptive').
--   5. Backfill extra.allowed_models with the 20 default Ollama Cloud models matching
--      service.DefaultOllamaCloudModelIDs() ONLY when BOTH credentials.model_mapping is
--      missing/empty AND extra.allowed_models is missing/empty (keeps upstream pricing
--      and deny-all safety gate intact without breaking existing accounts).
--
-- Rollback:
--   Take a full PostgreSQL snapshot before deployment. Because this migration preserves
--   all row IDs, proxies, credentials and extra snapshots, exact reverse SQL within the
--   same maintenance window (before new writes) restores touched rows from snapshot
--   schema pre_263:
--     BEGIN;
--     UPDATE accounts a SET platform=p.platform, credentials=p.credentials, extra=p.extra,
--       updated_at=p.updated_at FROM pre_263.accounts p WHERE a.id=p.id;
--     UPDATE groups g SET platform=p.platform, updated_at=p.updated_at
--       FROM pre_263.groups p WHERE g.id=p.id;
--     UPDATE proxy_account_bindings b SET platform=p.platform
--       FROM pre_263.proxy_account_bindings p WHERE b.id=p.id;
--     DELETE FROM platform_ip_policies WHERE platform IN ('ollama', 'ollama_cloud');
--     INSERT INTO platform_ip_policies SELECT * FROM pre_263.platform_ip_policies
--       WHERE platform IN ('ollama', 'ollama_cloud');
--     UPDATE channel_model_pricing c SET platform=p.platform
--       FROM pre_263.channel_model_pricing p WHERE c.id=p.id;
--     UPDATE channel_account_stats_model_pricing c SET platform=p.platform
--       FROM pre_263.channel_account_stats_model_pricing p WHERE c.id=p.id;
--     UPDATE channels c SET model_mapping=p.model_mapping
--       FROM pre_263.channels p WHERE c.id=p.id;
--     UPDATE composite_model_routes r SET target_platform=p.target_platform
--       FROM pre_263.composite_model_routes p WHERE r.id=p.id;
--     UPDATE user_platform_quotas q SET platform=p.platform, updated_at=p.updated_at
--       FROM pre_263.user_platform_quotas p WHERE q.id=p.id;
--     UPDATE settings s SET value=p.value, updated_at=p.updated_at
--       FROM pre_263.settings p WHERE s.key=p.key;
--     UPDATE error_passthrough_rules r SET platforms=p.platforms
--       FROM pre_263.error_passthrough_rules p WHERE r.id=p.id;
--     UPDATE channel_monitor_v2_config c SET platforms=p.platforms, version=p.version,
--       updated_at=p.updated_at FROM pre_263.channel_monitor_v2_config p WHERE c.id=p.id;
--     UPDATE sub2api_plugin_bindings b SET platform=p.platform, updated_at=p.updated_at
--       FROM pre_263.sub2api_plugin_bindings p WHERE b.id=p.id;
--     UPDATE ops_alert_silences s SET platform=p.platform
--       FROM pre_263.ops_alert_silences p WHERE s.id=p.id;
--     DELETE FROM schema_migrations WHERE filename='263_ollama_to_ollama_cloud.sql';
--     COMMIT;
--   For rollback after live traffic, restore the full snapshot.
--
-- Audit note:
--   Historical metrics/audit/usage log tables (usage_logs, ops_*, channel_monitor_v2_runs)
--   remain historical and are intentionally not rewritten. proxy_pools.platform_limits is
--   deprecated/rollback-only since 251 and remains unchanged.
DO $$
DECLARE
    -- Exact 20-model list matching backend/internal/service/ollama_cloud_models.go
    -- DefaultOllamaCloudModelIDs() (pinned by unit test).
    default_allowed_models CONSTANT jsonb := '[
        "nemotron-3-super",
        "glm-5.3",
        "gpt-oss:120b",
        "glm-5.3-flash",
        "kimi-k2.6",
        "kimi-k3",
        "deepseek-v4.1-flash",
        "minimax-m2.7",
        "mistral-large-3:675b",
        "glm-5.1",
        "glm-5.2",
        "gpt-oss:20b",
        "qwen3.5:397b",
        "kimi-k2.7-code",
        "nemotron-3-nano:30b",
        "minimax-m3",
        "gemma4:31b",
        "nemotron-3-ultra",
        "deepseek-v4-flash:0731",
        "deepseek-v4-pro:0813"
    ]'::jsonb;
    bad_ids text;
    cfg record;
    setting_json jsonb;
BEGIN
    LOCK TABLE accounts, groups, proxy_account_bindings, platform_ip_policies,
        channels, channel_model_pricing, channel_account_stats_model_pricing,
        composite_model_routes, user_platform_quotas, settings,
        error_passthrough_rules, channel_monitor_v2_config,
        sub2api_plugin_bindings, ops_alert_silences
        IN SHARE ROW EXCLUSIVE MODE;

    -- Preflight 1: fail explicitly if any user has live quotas for BOTH 'ollama' and 'ollama_cloud'.
    SELECT string_agg(q.id::text, ',' ORDER BY q.id) INTO bad_ids
    FROM user_platform_quotas q
    WHERE q.deleted_at IS NULL
      AND q.platform = 'ollama'
      AND EXISTS (
          SELECT 1
          FROM user_platform_quotas q2
          WHERE q2.deleted_at IS NULL
            AND q2.user_id = q.user_id
            AND q2.platform = 'ollama_cloud'
      );
    IF bad_ids IS NOT NULL THEN
        RAISE EXCEPTION 'Migration 263: conflicting live user_platform_quotas IDs [%] (both ollama and ollama_cloud exist)', bad_ids;
    END IF;

    -- Preflight 2: fail explicitly if enabled plugin bindings collide on (capability, account_type)
    -- or if any plugin binding collides on (plugin_id, capability, account_type).
    SELECT string_agg(b.id::text, ',' ORDER BY b.id) INTO bad_ids
    FROM sub2api_plugin_bindings b
    WHERE b.platform = 'ollama'
      AND (
          EXISTS (
              SELECT 1
              FROM sub2api_plugin_bindings b2
              WHERE b2.platform = 'ollama_cloud'
                AND b2.plugin_id = b.plugin_id
                AND b2.capability = b.capability
                AND b2.account_type = b.account_type
          )
          OR (
              b.enabled = TRUE
              AND EXISTS (
                  SELECT 1
                  FROM sub2api_plugin_bindings b2
                  WHERE b2.platform = 'ollama_cloud'
                    AND b2.enabled = TRUE
                    AND b2.capability = b.capability
                    AND b2.account_type = b.account_type
              )
          )
      );
    IF bad_ids IS NOT NULL THEN
        RAISE EXCEPTION 'Migration 263: conflicting sub2api_plugin_bindings IDs [%] (both ollama and ollama_cloud exist)', bad_ids;
    END IF;

    -- 1. Live accounts: rename platform, backfill account_mode/api_protocol if missing,
    --    and backfill extra.allowed_models when both model_mapping and allowed_models are empty.
    UPDATE accounts a
    SET platform = 'ollama_cloud',
        credentials = COALESCE(a.credentials, '{}'::jsonb)
            || CASE
                   WHEN NULLIF(btrim(COALESCE(a.credentials->>'account_mode', '')), '') IS NULL
                   THEN jsonb_build_object('account_mode', 'ollama_credits')
                   ELSE '{}'::jsonb
               END
            || CASE
                   WHEN NULLIF(btrim(COALESCE(a.credentials->>'api_protocol', '')), '') IS NULL
                   THEN jsonb_build_object('api_protocol', 'chat_completions')
                   ELSE '{}'::jsonb
               END,
        extra = CASE
            WHEN (
                     a.credentials->'model_mapping' IS NULL
                     OR jsonb_typeof(a.credentials->'model_mapping') <> 'object'
                     OR a.credentials->'model_mapping' = '{}'::jsonb
                 )
                 AND (
                     CASE
                         WHEN a.extra->'allowed_models' IS NULL THEN TRUE
                         WHEN jsonb_typeof(a.extra->'allowed_models') <> 'array' THEN TRUE
                         ELSE jsonb_array_length(a.extra->'allowed_models') = 0
                     END
                 )
            THEN COALESCE(a.extra, '{}'::jsonb)
                 || jsonb_build_object('allowed_models', default_allowed_models)
            ELSE a.extra
        END,
        updated_at = NOW()
    WHERE a.deleted_at IS NULL
      AND a.platform = 'ollama';

    -- 2. Live groups
    UPDATE groups
    SET platform = 'ollama_cloud',
        updated_at = NOW()
    WHERE deleted_at IS NULL
      AND platform = 'ollama';

    -- 3. Proxy account bindings (preserve all open and historical bindings for lifetime/active IP limits)
    UPDATE proxy_account_bindings
    SET platform = 'ollama_cloud'
    WHERE platform = 'ollama';

    -- 4. Platform IP policies (unique on platform): rename when target absent; drop obsolete row if target already exists
    UPDATE platform_ip_policies
    SET platform = 'ollama_cloud',
        updated_at = NOW()
    WHERE platform = 'ollama'
      AND NOT EXISTS (
          SELECT 1
          FROM platform_ip_policies
          WHERE platform = 'ollama_cloud'
      );
    DELETE FROM platform_ip_policies
    WHERE platform = 'ollama';

    -- 5. Channel model pricing and account stats model pricing
    UPDATE channel_model_pricing
    SET platform = 'ollama_cloud'
    WHERE platform = 'ollama';

    UPDATE channel_account_stats_model_pricing
    SET platform = 'ollama_cloud',
        updated_at = NOW()
    WHERE platform = 'ollama';

    -- 6. Channels model_mapping JSONB object key ('ollama' -> 'ollama_cloud')
    UPDATE channels ch
    SET model_mapping = CASE
            WHEN ch.model_mapping ? 'ollama_cloud'
                 AND jsonb_typeof(ch.model_mapping->'ollama') = 'object'
                 AND jsonb_typeof(ch.model_mapping->'ollama_cloud') = 'object'
            THEN (ch.model_mapping - 'ollama')
                 || jsonb_build_object(
                     'ollama_cloud',
                     (ch.model_mapping->'ollama') || (ch.model_mapping->'ollama_cloud')
                 )
            WHEN ch.model_mapping ? 'ollama_cloud'
            THEN ch.model_mapping - 'ollama'
            ELSE (ch.model_mapping - 'ollama')
                 || jsonb_build_object('ollama_cloud', ch.model_mapping->'ollama')
        END
    WHERE jsonb_typeof(ch.model_mapping) = 'object'
      AND ch.model_mapping ? 'ollama';

    -- 7. Composite model routes
    UPDATE composite_model_routes
    SET target_platform = 'ollama_cloud'
    WHERE deleted_at IS NULL
      AND target_platform = 'ollama';

    -- 8. Live user platform quotas
    UPDATE user_platform_quotas
    SET platform = 'ollama_cloud',
        updated_at = NOW()
    WHERE deleted_at IS NULL
      AND platform = 'ollama';

    -- 9. Platform-keyed JSON settings (default quotas, auth-source default quotas, scheduling thresholds)
    FOR cfg IN
        SELECT key, value
        FROM settings
        WHERE key IN ('default_platform_quotas', 'account_scheduling_thresholds')
           OR key LIKE 'auth_source_default_%_platform_quotas'
    LOOP
        BEGIN
            setting_json := COALESCE(NULLIF(btrim(cfg.value), '')::jsonb, '{}'::jsonb);
        EXCEPTION WHEN invalid_text_representation THEN
            RAISE EXCEPTION 'Migration 263: malformed JSON in setting %', cfg.key;
        END;
        IF jsonb_typeof(setting_json) <> 'object' THEN
            RAISE EXCEPTION 'Migration 263: expected JSON object in setting %', cfg.key;
        END IF;
        IF setting_json ? 'ollama' THEN
            IF setting_json ? 'ollama_cloud' THEN
                setting_json := setting_json - 'ollama';
            ELSE
                setting_json := (setting_json - 'ollama')
                    || jsonb_build_object('ollama_cloud', setting_json->'ollama');
            END IF;
            UPDATE settings
            SET value = setting_json::text,
                updated_at = NOW()
            WHERE key = cfg.key;
        END IF;
    END LOOP;

    -- 10. Error passthrough rules (replace 'ollama' with 'ollama_cloud' in JSONB array, deduped, order preserved)
    UPDATE error_passthrough_rules r
    SET platforms = COALESCE((
            SELECT jsonb_agg(elem ORDER BY ord)
            FROM (
                SELECT
                    CASE
                        WHEN elem = '"ollama"'::jsonb THEN '"ollama_cloud"'::jsonb
                        ELSE elem
                    END AS elem,
                    ord
                FROM jsonb_array_elements(r.platforms) WITH ORDINALITY AS t(elem, ord)
                WHERE NOT (
                    elem = '"ollama"'::jsonb
                    AND r.platforms ? 'ollama_cloud'
                )
            ) rewritten
        ), '[]'::jsonb)
    WHERE jsonb_typeof(r.platforms) = 'array'
      AND r.platforms ? 'ollama';

    -- 11. Channel monitor v2 config (rename platform entry 'ollama' -> 'ollama_cloud', deduped, bump version)
    UPDATE channel_monitor_v2_config c
    SET platforms = COALESCE((
            SELECT jsonb_agg(elem ORDER BY ord)
            FROM (
                SELECT
                    CASE
                        WHEN e->>'platform' = 'ollama' THEN e || '{"platform":"ollama_cloud"}'::jsonb
                        ELSE e
                    END AS elem,
                    ord
                FROM jsonb_array_elements(c.platforms) WITH ORDINALITY AS t(e, ord)
                WHERE NOT (
                    e->>'platform' = 'ollama'
                    AND EXISTS (
                        SELECT 1
                        FROM jsonb_array_elements(c.platforms) existing
                        WHERE existing->>'platform' = 'ollama_cloud'
                    )
                )
            ) rewritten
        ), '[]'::jsonb),
        version = c.version + 1,
        updated_at = NOW()
    WHERE jsonb_typeof(c.platforms) = 'array'
      AND EXISTS (
          SELECT 1
          FROM jsonb_array_elements(c.platforms) e
          WHERE e->>'platform' = 'ollama'
      );

    -- 12. Plugin bindings
    UPDATE sub2api_plugin_bindings
    SET platform = 'ollama_cloud',
        updated_at = NOW()
    WHERE platform = 'ollama';

    -- 13. Active ops alert silences
    UPDATE ops_alert_silences
    SET platform = 'ollama_cloud'
    WHERE platform = 'ollama'
      AND until > NOW();
END $$;
