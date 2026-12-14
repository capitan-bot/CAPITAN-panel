package config

import "testing"

func TestBrandingRejectsInjectedAccentAndRepository(t *testing.T) {
	t.Setenv("PANEL_BRAND_ACCENT", "red; background:url(https://example.invalid)")
	t.Setenv("PANEL_RELEASE_REPO", "owner/repo/../../another")
	t.Setenv("PANEL_BRAND_LOGO", "assets/img/../../api/action.png")
	if got := GetBranding().Accent; got != "#8b5cf6" {
		t.Fatalf("unsafe CSS value accepted: %q", got)
	}
	if got := ReleaseURL(); got != "" {
		t.Fatalf("unsafe repository accepted: %q", got)
	}
	if got := GetBranding().LogoPath; got != "" {
		t.Fatalf("unsafe logo path accepted: %q", got)
	}
	t.Setenv("PANEL_BRAND_ACCENT", "#AABBCC")
	t.Setenv("PANEL_RELEASE_REPO", "example/my-panel")
	t.Setenv("PANEL_BRAND_LOGO", "assets/img/my-logo.png")
	if GetBranding().Accent != "#aabbcc" || GetBranding().LogoPath != "assets/img/my-logo.png" || ReleaseURL() != "https://github.com/example/my-panel/releases" {
		t.Fatal("valid brand or release settings were rejected")
	}
}

func TestPanelLanguageDefaultsAndExplicitChoice(t *testing.T) {
	t.Setenv("PANEL_DEFAULT_LANGUAGE", "")
	if PanelLanguage("") != "fa-IR" || LanguageDirection(PanelLanguage("")) != "rtl" {
		t.Fatal("fresh visitors must have a consistent Persian RTL page")
	}
	t.Setenv("PANEL_DEFAULT_LANGUAGE", "en-US")
	if PanelLanguage("") != "en-US" || PanelLanguage("fa-IR") != "fa-IR" {
		t.Fatal("explicit language cookie must take priority over the default")
	}
	if PanelLanguage("<script>") != "en-US" || LanguageDirection("en-US") != "ltr" {
		t.Fatal("invalid language must not flow into HTML attributes")
	}
}
