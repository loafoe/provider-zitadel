/*
Copyright 2025 The Crossplane Authors.

Licensed under the Apache License, Version 2.0 (the "License");
you may not use this file except in compliance with the License.
You may obtain a copy of the License at

    http://www.apache.org/licenses/LICENSE-2.0

Unless required by applicable law or agreed to in writing, software
distributed under the License is distributed on an "AS IS" BASIS,
WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
See the License for the specific language governing permissions and
limitations under the License.
*/

package common

import (
	"errors"
	"testing"
	"time"

	"github.com/crossplane/crossplane-runtime/v2/pkg/gate"
	"k8s.io/apimachinery/pkg/runtime/schema"
)

var (
	organizationGVK = schema.GroupVersionKind{Group: "zitadel.m.crossplane.io", Version: "v1alpha1", Kind: "Organization"}
	projectGVK      = schema.GroupVersionKind{Group: "zitadel.m.crossplane.io", Version: "v1alpha1", Kind: "Project"}
)

// setupWithin reports whether calls receives within d.
func setupWithin(calls <-chan struct{}, d time.Duration) bool {
	select {
	case <-calls:
		return true
	case <-time.After(d):
		return false
	}
}

func TestSetupWhenReady(t *testing.T) {
	boom := errors.New("boom")

	cases := map[string]struct {
		reason string
		// gated is whether setupWhenReady gets a gate.
		gated bool
		// ready lists the kinds whose CRD exists.
		ready   []schema.GroupVersionKind
		err     error
		wantErr error
		wantRun bool
	}{
		"NoGate": {
			reason:  "Without a gate the controller is set up at once",
			wantRun: true,
		},
		"NoGateError": {
			reason:  "Without a gate a setup error is returned to the caller",
			err:     boom,
			wantErr: boom,
			wantRun: true,
		},
		"CRDMissing": {
			reason:  "With a gate the controller waits while its CRD does not exist",
			gated:   true,
			wantRun: false,
		},
		"OtherCRDReady": {
			reason:  "The CRD of another kind does not start the controller",
			gated:   true,
			ready:   []schema.GroupVersionKind{projectGVK},
			wantRun: false,
		},
		"CRDReady": {
			reason:  "The controller is set up once the CRD of its kind exists",
			gated:   true,
			ready:   []schema.GroupVersionKind{organizationGVK},
			wantRun: true,
		},
	}

	for name, tc := range cases {
		t.Run(name, func(t *testing.T) {
			calls := make(chan struct{}, 1)
			setup := func() error {
				calls <- struct{}{}
				return tc.err
			}

			var g *gate.Gate[schema.GroupVersionKind]
			var err error
			if tc.gated {
				g = new(gate.Gate[schema.GroupVersionKind])
				err = setupWhenReady(g, organizationGVK, setup)
			} else {
				err = setupWhenReady(nil, organizationGVK, setup)
			}

			if !errors.Is(err, tc.wantErr) {
				t.Errorf("\n%s\nsetupWhenReady(...): want error %v, got %v", tc.reason, tc.wantErr, err)
			}

			for _, gvk := range tc.ready {
				g.Set(gvk, true)
			}

			// The gate runs a released setup on its own goroutine. Waiting for
			// one that must not run proves only that it did not run in time,
			// so that wait is kept short.
			wait := 50 * time.Millisecond
			if tc.wantRun {
				wait = 5 * time.Second
			}

			if got := setupWithin(calls, wait); got != tc.wantRun {
				t.Errorf("\n%s\nsetupWhenReady(...): want setup run %v, got %v", tc.reason, tc.wantRun, got)
			}
		})
	}
}

// syncGate hands back what it is given to register, so a test can run it on
// its own goroutine and see it panic.
type syncGate struct {
	registered func()
}

func (g *syncGate) Register(fn func(), _ ...schema.GroupVersionKind) { g.registered = fn }

func (g *syncGate) Set(_ schema.GroupVersionKind, _ bool) bool { return false }

func TestSetupWhenReadyPanicsOnLateError(t *testing.T) {
	g := &syncGate{}
	if err := setupWhenReady(g, organizationGVK, func() error { return errors.New("boom") }); err != nil {
		t.Fatalf("setupWhenReady(...): a gated setup returns no error of its own, got %v", err)
	}

	if g.registered == nil {
		t.Fatal("setupWhenReady(...): want the setup registered with the gate, got nothing registered")
	}

	defer func() {
		if recover() == nil {
			t.Error("a gated setup that fails after the manager started must panic, so the provider restarts; it did not")
		}
	}()

	g.registered()
}
