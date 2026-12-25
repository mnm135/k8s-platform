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
)
