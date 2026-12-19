// Copyright 2026 ScreenSwoop Contributors
// Licensed under the ScreenSwoop Community License 1.0

package server

import (
	"context"
	"testing"
	"time"
)

func TestMessageLargerThanBurst(t *testing.T) {
	limiter := newRateLimiter(1_000_000)
	ctx, cancel := context.WithTimeout(context.Background(), time.Second)
	defer cancel()
	start := time.Now()
	if err := limiter.Wait(ctx, 1_050_000); err != nil {
		t.Fatal(err)
	}
	if time.Since(start) < 45*time.Millisecond {
		t.Fatal("message bypassed bandwidth cap")
	}
}
