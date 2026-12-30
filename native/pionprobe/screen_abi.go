//go:build fadcast_internal

package main

/*
#include <stdint.h>
#include <stddef.h>
*/
import "C"
import "unsafe"

//export FCScreenABI
func FCScreenABI() C.uint32_t { return 0x46435302 }

//export FCScreenReserve
func FCScreenReserve(config unsafe.Pointer, n C.size_t) C.uint64_t {
	return reserveABI(config, n, true)
}

//export FCScreenOp
func FCScreenOp(id C.uint64_t, op C.uint32_t, in unsafe.Pointer, n C.size_t, out unsafe.Pointer, cap C.size_t) C.int32_t {
	return opABI(id, op, in, n, out, cap, true)
}

//export FCScreenClose
func FCScreenClose(id C.uint64_t) { closeABI(id, true) }
