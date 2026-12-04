// SPDX-License-Identifier: MIT

package hive

import (
	"context"
	"errors"
	"testing"

	"github.com/stretchr/testify/require"
	"github.com/wippyai/runtime/api/event"
	"github.com/wippyai/runtime/api/registry"
	"github.com/wippyai/runtime/api/supervisor"
	"github.com/wippyai/runtime/system/eventbus"
	supervisorsystem "github.com/wippyai/runtime/system/supervisor"

	"github.com/wippyai/bee/native/mcpserve"
)

type listenerInfo struct{ state supervisor.ServiceState }

func (l listenerInfo) GetState(registry.ID) (supervisor.ServiceState, error) {
	if l.state.Status == "" {
		return supervisor.ServiceState{}, errors.New("unknown service")
	}
	return l.state, nil
}
func (listenerInfo) GetAllStates() []supervisor.ServiceState { return nil }

func listening(address string) supervisorsystem.State {
	return supervisorsystem.State{Status: supervisor.StatusRunning, Details: "service listening on " + address}
}

func update(bus event.Bus, id string, state supervisorsystem.State) {
	bus.Send(context.Background(), event.Event{System: supervisor.System, Kind: supervisor.ServiceUpdate, Path: id, Data: state})
}

func publisher(t *testing.T, info supervisor.ServiceInfo) (*gatewayPublisher, event.Bus, string, chan struct{}) {
	t.Helper()
	bus := eventbus.NewBus()
	state := t.TempDir()
	applied := make(chan struct{}, 16)
	p, err := newGatewayPublisher(context.Background(), bus, info, state, func() { applied <- struct{}{} })
	require.NoError(t, err)
	t.Cleanup(p.close)
	return p, bus, state, applied
}

func TestGatewayEndpointIsPublishedWhenTheListenerAlreadyRuns(t *testing.T) {
	info := listenerInfo{state: supervisor.ServiceState{Status: supervisor.StatusRunning, Details: "service listening on 127.0.0.1:4100"}}
	_, _, state, _ := publisher(t, info)
	address, err := mcpserve.Lookup(state)
	require.NoError(t, err)
	require.Equal(t, "127.0.0.1:4100", address)
}

func TestGatewayEndpointFollowsTheListener(t *testing.T) {
	_, bus, state, applied := publisher(t, listenerInfo{})
	_, err := mcpserve.Lookup(state)
	require.ErrorIs(t, err, mcpserve.ErrNoEndpoint)

	update(bus, "bee:gateway_listener", listening("127.0.0.1:4101"))
	<-applied
	address, err := mcpserve.Lookup(state)
	require.NoError(t, err)
	require.Equal(t, "127.0.0.1:4101", address)

	update(bus, "bee:other", listening("127.0.0.1:9"))
	update(bus, "bee:gateway_listener", listening("127.0.0.1:4102"))
	<-applied
	address, err = mcpserve.Lookup(state)
	require.NoError(t, err)
	require.Equal(t, "127.0.0.1:4102", address)

	update(bus, "bee:gateway_listener", supervisorsystem.State{Status: supervisor.StatusStopped})
	<-applied
	_, err = mcpserve.Lookup(state)
	require.ErrorIs(t, err, mcpserve.ErrNoEndpoint)
}

func TestGatewayEndpointIsWithdrawnOnClose(t *testing.T) {
	p, bus, state, applied := publisher(t, listenerInfo{})
	update(bus, "bee:gateway_listener", listening("127.0.0.1:4103"))
	<-applied
	p.close()
	_, err := mcpserve.Lookup(state)
	require.ErrorIs(t, err, mcpserve.ErrNoEndpoint)
}
