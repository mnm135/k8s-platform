package main

import (
	"github.com/prometheus/client_golang/prometheus"
	"github.com/prometheus/client_golang/prometheus/promauto"
)

var (
	httpRequests = promauto.NewCounterVec(prometheus.CounterOpts{
		Name: "http_requests_total", Help: "HTTP requests by handler and status code.",
	}, []string{"handler", "code"})
	httpDuration = promauto.NewHistogramVec(prometheus.HistogramOpts{
		Name: "http_request_duration_seconds", Help: "HTTP request latency by handler.",
	}, []string{"handler"})
	ordersProcessed = promauto.NewCounter(prometheus.CounterOpts{
		Name: "orders_processed_total", Help: "Orders processed by the worker.",
	})
	// Every API replica reports the same table, so aggregate with max, not sum.
	outboxPending = promauto.NewGauge(prometheus.GaugeOpts{
		Name: "orders_outbox_pending", Help: "Events waiting in the outbox table.",
	})
	outboxOldest = promauto.NewGauge(prometheus.GaugeOpts{
		Name: "orders_outbox_oldest_seconds", Help: "Age of the oldest event in the outbox table.",
	})
)
