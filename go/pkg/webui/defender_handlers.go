package webui

import (
	"fmt"
	"net/http"
	"strings"
	"time"

	"github.com/puxu/btrfs-win/go/pkg/defender"
)

func (s *Server) handleGetDefenderStatus(w http.ResponseWriter, r *http.Request) {
	st := s.defender.Status(r.Context())
	writeJSON(w, http.StatusOK, st)
}

func (s *Server) handleDefenderExclusion(w http.ResponseWriter, r *http.Request) {
	var req defender.ExclusionRequest
	if err := decodeJSON(r, &req); err != nil {
		writeAPIError(w, http.StatusBadRequest, defender.CodeInvalidRequest, "invalid JSON body: "+err.Error())
		return
	}

	actionLabel := strings.ToLower(strings.TrimSpace(req.Action))
	if actionLabel == "" {
		actionLabel = "unknown"
	}
	kindLabel := strings.ToLower(strings.TrimSpace(req.Kind))
	if kindLabel == "" {
		kindLabel = "unknown"
	}

	start := time.Now()
	jobAction := "defender.exclusion." + actionLabel
	summary := fmt.Sprintf("Defender %s %s exclusion %q", actionLabel, kindLabel, strings.TrimSpace(req.Target))
	jobID := s.store.StartJob(jobAction, "", "go", summary)

	res, err := s.defender.ApplyExclusion(r.Context(), req)
	dur := time.Since(start)
	if err != nil {
		if de, ok := defender.AsError(err); ok {
			s.store.FinishJob(jobID, false, dur, fmt.Sprintf("%s (%s)", summary, de.Code), de.Error())
			writeAPIError(w, de.HTTPStatus, de.Code, de.Message)
			return
		}
		s.store.FinishJob(jobID, false, dur, summary+" (failed)", err.Error())
		writeAPIError(w, http.StatusInternalServerError, defender.CodeDefenderFailed, err.Error())
		return
	}

	outMsg := fmt.Sprintf("OK: %s %s exclusion %q (paths=%d, processes=%d)",
		res.Action, res.Kind, res.Target, len(res.Status.ExclusionPaths), len(res.Status.ExclusionProcesses))
	s.store.FinishJob(jobID, true, dur, fmt.Sprintf("Defender %s %s exclusion %q", res.Action, res.Kind, res.Target), outMsg)
	writeJSON(w, http.StatusOK, res)
}
