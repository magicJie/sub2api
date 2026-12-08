package migrations_test

import (
	"encoding/json"
	"regexp"
	"strings"
	"testing"

	"github.com/Wei-Shaw/sub2api/internal/service"
	"github.com/Wei-Shaw/sub2api/migrations"
	"github.com/stretchr/testify/require"
)

const ollamaToOllamaCloudMigrationFile = "263_ollama_to_ollama_cloud.sql"

func stripSQLLineComments(content string) string {
	var b strings.Builder
	for _, line := range strings.Split(content, "\n") {
		if idx := strings.Index(line, "--"); idx >= 0 {
			line = line[:idx]
		}
		_, _ = b.WriteString(line)
		_, _ = b.WriteString("\n")
	}
	return b.String()
}

func TestOllamaToOllamaCloudMigration_StructureAndCoverage(t *testing.T) {
	raw, err := migrations.FS.ReadFile(ollamaToOllamaCloudMigrationFile)
	require.NoError(t, err)
	fullText := string(raw)

	// Must never contain expand_migrations.py delimiter token anywhere.
	require.NotContains(t, fullText, "$EXPAND$")

	sql := strings.Join(strings.Fields(stripSQLLineComments(fullText)), " ")
	require.True(t, strings.HasPrefix(sql, "DO $$"), "migration 263 must run inside a single atomic DO $$ block")
	require.True(t, strings.HasSuffix(sql, "END $$;"), "migration 263 must close DO $$ block cleanly")
	require.Contains(t, sql, "LOCK TABLE")

	// Verify every affected table and required credential/extra backfill is present.
	requiredFragments := []string{
		"UPDATE accounts a SET platform = 'ollama_cloud'",
		"jsonb_build_object('account_mode', 'ollama_credits')",
		"jsonb_build_object('api_protocol', 'chat_completions')",
		"jsonb_build_object('allowed_models', default_allowed_models)",
		"UPDATE groups SET platform = 'ollama_cloud'",
		"UPDATE proxy_account_bindings SET platform = 'ollama_cloud'",
		"UPDATE platform_ip_policies SET platform = 'ollama_cloud'",
		"UPDATE channel_model_pricing SET platform = 'ollama_cloud'",
		"UPDATE channel_account_stats_model_pricing SET platform = 'ollama_cloud'",
		"UPDATE channels ch",
		"UPDATE composite_model_routes SET target_platform = 'ollama_cloud'",
		"UPDATE user_platform_quotas SET platform = 'ollama_cloud'",
		"'default_platform_quotas', 'account_scheduling_thresholds'",
		"auth_source_default_%_platform_quotas",
		"UPDATE error_passthrough_rules r",
		"UPDATE channel_monitor_v2_config c",
		"UPDATE sub2api_plugin_bindings SET platform = 'ollama_cloud'",
		"UPDATE ops_alert_silences SET platform = 'ollama_cloud'",
	}
	for _, fragment := range requiredFragments {
		require.Contains(t, sql, fragment)
	}

	// Verify extra usage snapshot / auto_refresh keys are never stripped.
	require.NotContains(t, sql, "ollama_cloud_usage_api_snapshot")
	require.NotContains(t, sql, "ollama_cloud_usage_auto_refresh")

	// Verify CASE guard protects jsonb_array_length from non-array planner reordering.
	require.Contains(t, sql, "WHEN jsonb_typeof(a.extra->'allowed_models') <> 'array' THEN TRUE ELSE jsonb_array_length(a.extra->'allowed_models') = 0")
}

func TestOllamaToOllamaCloudMigration_DefaultAllowedModelsMatchServiceCatalog(t *testing.T) {
	raw, err := migrations.FS.ReadFile(ollamaToOllamaCloudMigrationFile)
	require.NoError(t, err)

	re := regexp.MustCompile(`(?s)default_allowed_models\s+CONSTANT\s+jsonb\s*:=\s*'(\[.*?\])'::jsonb`)
	matches := re.FindSubmatch(raw)
	require.Len(t, matches, 2, "must embed default_allowed_models JSON array constant")

	var migrationModels []string
	require.NoError(t, json.Unmarshal(matches[1], &migrationModels))

	serviceModels := service.DefaultOllamaCloudModelIDs()
	require.Equal(t, serviceModels, migrationModels, "migration 263 default_allowed_models must match service.DefaultOllamaCloudModelIDs() exactly")
	require.Len(t, migrationModels, 20)
}
