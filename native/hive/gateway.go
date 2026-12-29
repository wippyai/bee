// SPDX-License-Identifier: MIT

package hive

import (
	"context"
	"strings"
	"sync"

	"github.com/wippyai/runtime/api/event"
	"github.com/wippyai/runtime/api/registry"
	"github.com/wippyai/runtime/api/supervisor"
	supervisorsystem "github.com/wippyai/runtime/system/supervisor"

	"github.com/wippyai/bee/native/mcpserve"
)

// gatewayListener is the node's gateway listener service.
const gatewayListener = "bee:gateway_listener"

const listeningPrefix = "service listening on "

// gatewayPublisher keeps the gateway endpoint in the state directory for
// processes outside the node.
type gatewayPublisher struct {
	bus   event.Bus
	id    event.SubscriberID
	state string
	stop  context.CancelFunc
	done  sync.WaitGroup
	after func()
}

// startGatewayPublisher publishes the listener's endpoint until closed; a
// running listener is read after subscribing, so no report is missed.
func startGatewayPublisher(ctx context.Context, bus event.Bus, info supervisor.ServiceInfo, state string) (*gatewayPublisher, error) {
	return newGatewayPublisher(ctx, bus, info, state, nil)
}

// newGatewayPublisher also runs a function after each applied listener event.
func newGatewayPublisher(ctx context.Context, bus event.Bus, info supervisor.ServiceInfo, state string, after func()) (*gatewayPublisher, error) {
	events := make(chan event.Event, 16)
	id, err := bus.SubscribeP(ctx, supervisor.System, supervisor.ServiceUpdate, events)
	if err != nil {
		return nil, err
	}
	loop, cancel := context.WithCancel(context.Background())
	p := &gatewayPublisher{bus: bus, id: id, state: state, stop: cancel, after: after}
	if info != nil {
		if current, err := info.GetState(registry.ParseID(gatewayListener)); err == nil {
			_ = p.apply(current.Status, current.Details)
		}
	}
	p.done.Add(1)
	go func() {
		defer p.done.Done()
		for {
			select {
			case <-loop.Done():
				return
			case item := <-events:
				if item.Path != gatewayListener {
					continue
				}
				if current, ok := item.Data.(supervisorsystem.State); ok {
					_ = p.apply(current.Status, current.Details)
				}
				if p.after != nil {
					p.after()
				}
			}
		}
	}()
	return p, nil
}

func (p *gatewayPublisher) apply(status string, details any) error {
	if status == supervisor.StatusRunning {
		if text, ok := details.(string); ok && strings.HasPrefix(text, listeningPrefix) {
			return mcpserve.Publish(p.state, strings.TrimPrefix(text, listeningPrefix))
		}
		return nil
	}
	return mcpserve.Withdraw(p.state)
}

func (p *gatewayPublisher) close() {
	p.bus.Unsubscribe(context.Background(), p.id)
	p.stop()
	p.done.Wait()
	_ = mcpserve.Withdraw(p.state)
}
