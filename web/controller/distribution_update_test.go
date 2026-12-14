package controller

import (
	"net/http"
	"net/http/httptest"
	"strings"
	"testing"

	"github.com/gin-gonic/gin"
	"github.com/mhsanaei/3x-ui/v2/database/model"
)

// Exercise the real route table even for the owner: a hidden upload button must
// not leave a way to overwrite the branded distribution with an upstream binary.
func TestCustomDistributionBlocksUnmanagedBinaryReplacement(t *testing.T) {
	gin.SetMode(gin.TestMode)
	owner := &model.User{Id: 1, Username: "owner", Enable: true, IsSuperAdmin: true}
	r := gin.New()
	r.Use(func(c *gin.Context) {
		c.Set("LOGIN_USER_ROW", owner)
		c.Next()
	})
	(&ServerController{}).initRouter(r.Group("/panel/api/server"))
	for _, path := range []string{"updatePanel", "uploadPanelBinary", "fetchPanelBinary", "applyPanelBinary"} {
		t.Run(path, func(t *testing.T) {
			w := httptest.NewRecorder()
			req := httptest.NewRequest(http.MethodPost, "/panel/api/server/"+path, nil)
			req.Header.Set("X-Requested-With", "XMLHttpRequest")
			r.ServeHTTP(w, req)
			if w.Code != http.StatusConflict || !strings.Contains(w.Body.String(), `"success":false`) {
				t.Fatalf("unmanaged replacement was not refused: status=%d body=%s", w.Code, w.Body.String())
			}
		})
	}
}
