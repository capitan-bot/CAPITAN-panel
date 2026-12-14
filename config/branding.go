package config

import (
	"os"
	"regexp"
	"strings"
	"unicode"
)

// ManagedUpdates keeps this distribution on its own verified release channel.
// The original binary updater would replace the custom panel with an upstream
// release and discard the UI and distribution settings. Updates use install.sh.
const ManagedUpdates = true

var (
	brandAccentPattern = regexp.MustCompile(`^#[0-9a-fA-F]{6}$`)
	brandLogoPattern   = regexp.MustCompile(`^assets/img/[A-Za-z0-9][A-Za-z0-9_./-]*\.(png|jpe?g|webp|svg)$`)
	releaseRepoPattern = regexp.MustCompile(`^[A-Za-z0-9][A-Za-z0-9_.-]*/[A-Za-z0-9][A-Za-z0-9_.-]*$`)
)

type Branding struct {
	Name     string
	Tagline  string
	Accent   string
	LogoPath string
}

// Branding is presentation only. Internal service, database, and module names
// remain compatible with VPN-UI so branding cannot break runtime paths.
func GetBranding() Branding {
	accent := strings.TrimSpace(os.Getenv("PANEL_BRAND_ACCENT"))
	if !brandAccentPattern.MatchString(accent) {
		accent = "#8b5cf6"
	}
	logo := strings.TrimSpace(os.Getenv("PANEL_BRAND_LOGO"))
	if !brandLogoPattern.MatchString(logo) || strings.Contains(logo, "..") {
		logo = ""
	}
	return Branding{
		Name:     brandText(os.Getenv("PANEL_BRAND_NAME"), "پنل من", 80),
		Tagline:  brandText(os.Getenv("PANEL_BRAND_TAGLINE"), "مدیریت یکپارچهٔ کاربران و اتصال‌ها", 160),
		Accent:   strings.ToLower(accent),
		LogoPath: logo,
	}
}

func brandText(value, fallback string, limit int) string {
	value = strings.TrimSpace(strings.Map(func(r rune) rune {
		if unicode.IsControl(r) {
			return -1
		}
		return r
	}, value))
	if value == "" {
		return fallback
	}
	runes := []rune(value)
	if len(runes) > limit {
		value = string(runes[:limit])
	}
	return value
}

// PanelLanguage only accepts languages shipped by the panel. An explicit
// language cookie wins; fresh visitors get Persian unless configured otherwise.
func PanelLanguage(cookie string) string {
	languages := map[string]bool{
		"ar-EG": true, "en-US": true, "fa-IR": true, "zh-CN": true,
		"zh-TW": true, "ja-JP": true, "ru-RU": true, "vi-VN": true,
		"es-ES": true, "id-ID": true, "uk-UA": true, "tr-TR": true,
		"pt-BR": true,
	}
	if languages[cookie] {
		return cookie
	}
	if value := strings.TrimSpace(os.Getenv("PANEL_DEFAULT_LANGUAGE")); languages[value] {
		return value
	}
	return "fa-IR"
}

func LanguageDirection(lang string) string {
	if strings.HasPrefix(lang, "fa-") || strings.HasPrefix(lang, "ar-") {
		return "rtl"
	}
	return "ltr"
}

func ReleaseRepository() string {
	repo := strings.TrimSpace(os.Getenv("PANEL_RELEASE_REPO"))
	if !releaseRepoPattern.MatchString(repo) || strings.Contains(repo, "..") {
		return ""
	}
	return repo
}

func ReleaseURL() string {
	if repo := ReleaseRepository(); repo != "" {
		return "https://github.com/" + repo + "/releases"
	}
	return ""
}

func ManagedUpdateMessage() string {
	return "این نسخه از مخزن اختصاصی به‌روزرسانی می‌شود؛ دستور install.sh همان مخزن را دوباره اجرا کنید. / Update this distribution using its own install.sh and verified release."
}
