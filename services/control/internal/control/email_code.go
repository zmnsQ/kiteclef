package control

import (
	"context"
	"crypto/hmac"
	"crypto/rand"
	"crypto/sha256"
	"encoding/hex"
	"fmt"
	"math/big"
	"net/mail"
	"strings"
	"time"
)

const (
	codeLifetime = 10 * time.Minute
	codeCooldown = time.Minute
)

type CodeSender interface {
	SendCode(context.Context, string, string) error
}

type emailProof struct {
	Nonce, Digest string
	Until, Resend int64
	Failures      int
}

type pendingEmail struct {
	Nonce string
	Until int64
}

func mailbox(address string) bool {
	m, err := mail.ParseAddress(address)
	return err == nil && m.Address == address && !strings.ContainsAny(address, "\r\n<>")
}

func (s *Server) emailDigest(nonce, email, code string) string {
	key := s.cfg.EmailCodeKey
	if len(key) == 0 {
		key = s.cfg.Key
	}
	m := hmac.New(sha256.New, key)
	fmt.Fprintf(m, "remoteDesktop/v1/registration-email\x00%s\x00%s\x00%s", nonce, email, code)
	return hex.EncodeToString(m.Sum(nil))
}

func (s *Server) issueEmailCode(ctx context.Context, o call) result {
	if s.cfg.EmailSender == nil {
		return fail("FORBIDDEN")
	}
	email := strings.ToLower(strings.TrimSpace(str(o.data, "email")))
	if !mailbox(email) {
		return fail("INVALID_MESSAGE")
	}
	id := s.mac("registration-mailbox:" + email)
	nonce := token()
	out := good(M{"expires_in": int(codeLifetime.Seconds()), "retry_after": int(codeCooldown.Seconds())})
	out.status = 202
	err := s.transaction(ctx, func(u *unit) {
		mode := s.registrationMode(u)
		if mode == "closed" {
			out = fail("FORBIDDEN")
			return
		}
		if !rate(u, "email-code-ip:"+o.source, 12, 10*time.Minute) {
			out = fail("RATE_LIMITED")
			return
		}
		if mode == "invite" {
			if _, _, ok := s.invitation(u, str(o.data, "invite_code")); !ok {
				out = fail("FORBIDDEN")
				return
			}
		}
		var prior emailProof
		var pending pendingEmail
		if u.get("email_code", id, &prior) && prior.Resend > u.now.Unix() ||
			u.get("email_pending", id, &pending) && pending.Until > u.now.Unix() {
			out = fail("RATE_LIMITED")
			return
		}
		if !rate(u, "email-code-destination:"+id, 8, time.Hour) ||
			!rate(u, "email-code-global", 120, 10*time.Minute) {
			out = fail("RATE_LIMITED")
			return
		}
		until := after(u.now, codeCooldown)
		u.put("email_pending", id, pendingEmail{nonce, until}, until)
	})
	if err != nil {
		return fail("UNAVAILABLE")
	}
	if out.code != "" {
		return out
	}

	// SMTP is deliberately outside the store lock. Keep the last delivered code
	// usable if a replacement email fails. Existing accounts get identical mail.
	n, sendErr := rand.Int(rand.Reader, big.NewInt(1_000_000))
	var code string
	if sendErr == nil {
		code = fmt.Sprintf("%06d", n.Int64())
		sendCtx, cancel := context.WithTimeout(ctx, 10*time.Second)
		sendErr = s.cfg.EmailSender.SendCode(sendCtx, email, code)
		cancel()
	}
	// A disconnected HTTP caller must not leave a reservation or discard a
	// message already accepted by the mail server.
	finishCtx, cancel := context.WithTimeout(context.WithoutCancel(ctx), 3*time.Second)
	defer cancel()
	err = s.transaction(finishCtx, func(u *unit) {
		var pending pendingEmail
		if !u.get("email_pending", id, &pending) || pending.Nonce != nonce {
			out = fail("UNAVAILABLE")
			return
		}
		u.del("email_pending", id)
		if sendErr != nil {
			out = fail("UNAVAILABLE")
			return
		}
		proof := emailProof{Nonce: nonce, Digest: s.emailDigest(nonce, email, code), Until: after(u.now, codeLifetime), Resend: after(u.now, codeCooldown)}
		u.put("email_code", id, proof, proof.Until)
	})
	if err != nil {
		return fail("UNAVAILABLE")
	}
	return out
}

// Called inside account creation's transaction after validating the invitation.
// A consumed code retains its delivery cooldown even after successful signup.
func (s *Server) consumeEmailCode(u *unit, email, code string) bool {
	id := s.mac("registration-mailbox:" + email)
	var p emailProof
	if !u.get("email_code", id, &p) || p.Until <= u.now.Unix() || p.Failures >= 5 || p.Digest == "" {
		return false
	}
	if code == "" {
		return false
	}
	ok := hmac.Equal([]byte(s.emailDigest(p.Nonce, email, code)), []byte(p.Digest))
	if ok {
		p.Digest = ""
	} else {
		p.Failures++
	}
	u.put("email_code", id, p, p.Until)
	return ok
}
