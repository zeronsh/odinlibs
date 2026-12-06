// The Go side of async/bench: the same measures, for comparison. go run . (GOMAXPROCS as the machine's cores).
package main

import (
	"fmt"
	"io"
	"net"
	"runtime"
	"sync"
	"sync/atomic"
	"time"
)

const N = 1_000_000

func report(name string, start time.Time, ops int) {
	fmt.Printf("%-32s %8.1f ns/op\n", name, float64(time.Since(start).Nanoseconds())/float64(ops))
}

func withProcs(n int, f func()) {
	old := runtime.GOMAXPROCS(n)
	defer runtime.GOMAXPROCS(old)
	f()
}

func main() {
	all := runtime.NumCPU()
	withProcs(1, func() {
		start := time.Now()
		for i := 0; i < N; i++ {
			done := make(chan struct{})
			go func() { close(done) }()
			<-done
		}
		report("spawn+await (1 loop)", start, N)
	})
	withProcs(all, func() {
		start := time.Now()
		var wg sync.WaitGroup
		dones := make([]chan struct{}, N)
		for i := range dones {
			d := make(chan struct{})
			dones[i] = d
			wg.Add(1)
			go func() { close(d); wg.Done() }()
		}
		for _, d := range dones {
			<-d
		}
		wg.Wait()
		report("spawn 1M, then await (all loops)", start, N)
	})
	withProcs(1, func() {
		start := time.Now()
		var wg sync.WaitGroup
		for k := 0; k < 2; k++ {
			wg.Add(1)
			go func() {
				for i := 0; i < N/2; i++ {
					runtime.Gosched()
				}
				wg.Done()
			}()
		}
		wg.Wait()
		report("yield (1 loop)", start, N)
	})
	for _, procs := range []int{1, all} {
		withProcs(procs, func() {
			ping, pong := make(chan int), make(chan int)
			go func() {
				for v := range ping {
					pong <- v
				}
			}()
			start := time.Now()
			for i := 0; i < N; i++ {
				ping <- i
				<-pong
			}
			close(ping)
			name := "chan round trip (all loops)"
			if procs == 1 {
				name = "chan round trip (1 loop)"
			}
			report(name, start, N)
		})
	}
	withProcs(1, func() {
		c := make(chan int, 1024)
		start := time.Now()
		go func() {
			for i := 0; i < 10*N; i++ {
				c <- i
			}
			close(c)
		}()
		for range c {
		}
		report("chan one way, cap 1024", start, 10*N)
	})
	{
		var m sync.Mutex
		start := time.Now()
		for i := 0; i < 10*N; i++ {
			m.Lock()
			m.Unlock()
		}
		report("mutex lock+unlock, uncontended", start, 10*N)
	}
	{
		const sleepers = 100_000
		start := time.Now()
		withProcs(1, func() {
			var wg sync.WaitGroup
			wg.Add(sleepers)
			for i := 0; i < sleepers; i++ {
				go func() {
					time.Sleep(time.Millisecond)
					wg.Done()
				}()
			}
			wg.Wait()
		})
		fmt.Printf("%-32s %8.1f ns/op\n", "sleep 1 ms, 100k at once (1 loop)", float64((time.Since(start)-time.Millisecond).Nanoseconds())/sleepers)
	}
	{
		// The channel round trip with both ends waiting under a deadline: a timer each wait, stopped when it is not
		// needed, as a select on the channel and the timer.
		ping, pong := make(chan int), make(chan int)
		start := time.Now()
		withProcs(1, func() {
			go func() {
				t := time.NewTimer(time.Hour)
				for {
					t.Reset(time.Hour)
					select {
					case v, ok := <-ping:
						if !ok {
							return
						}
						pong <- v
					case <-t.C:
						return
					}
				}
			}()
			t := time.NewTimer(time.Hour)
			for i := 0; i < N; i++ {
				ping <- i
				t.Reset(time.Hour)
				select {
				case <-pong:
				case <-t.C:
				}
			}
			close(ping)
		})
		report("chan round trip, deadline (1 loop)", start, N)
	}
	{
		const clients, per = 64, 5_000
		ln, _ := net.Listen("tcp", "127.0.0.1:0")
		go func() {
			for {
				c, err := ln.Accept()
				if err != nil {
					return
				}
				go func(c net.Conn) {
					defer c.Close()
					buf := make([]byte, 64)
					for {
						n, err := c.Read(buf)
						if err != nil || n == 0 {
							return
						}
						if _, err := c.Write(buf[:n]); err != nil {
							return
						}
					}
				}(c)
			}
		}()
		var messages int64
		start := time.Now()
		var wg sync.WaitGroup
		for i := 0; i < clients; i++ {
			wg.Add(1)
			go func() {
				defer wg.Done()
				c, err := net.Dial("tcp", ln.Addr().String())
				if err != nil {
					panic(err)
				}
				defer c.Close()
				msg, back := make([]byte, 64), make([]byte, 64)
				for j := 0; j < per; j++ {
					c.Write(msg)
					if _, err := io.ReadFull(c, back); err != nil {
						return
					}
					atomic.AddInt64(&messages, 1)
				}
			}()
		}
		wg.Wait()
		d := time.Since(start)
		ln.Close()
		fmt.Printf("%-32s %8.0f msgs/s\n", "tcp echo, 64 clients", float64(messages)/d.Seconds())
	}
}
