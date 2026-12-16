package v1

import (
	"crypto/sha256"
	"encoding/base32"
	"strings"

	"k8s.io/apimachinery/pkg/types"
)

// RuntimeID identifies a declared task without depending on its deployment revision.
func RuntimeID(ns string, uid types.UID, name string) string {
	s := sha256.Sum256([]byte(ns + "\x00" + string(uid) + "\x00" + name))
	return "r" + strings.ToLower(base32.StdEncoding.WithPadding(base32.NoPadding).EncodeToString(s[:]))[:30]
}
