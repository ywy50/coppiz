package main

/*
#include <stdlib.h>
#include "coppiz.h"
*/
import "C"
import (
	"bytes"
	"os"
	"unsafe"
)

func check(err *C.char) {
	if err != nil {
		panic(C.GoString(err))
	}
}

func main() {
	dir, err := os.MkdirTemp("", "coppiz-go")
	if err != nil {
		panic(err)
	}
	defer os.RemoveAll(dir)
	path, name := C.CString(dir), C.CString("events")
	defer C.free(unsafe.Pointer(path))
	defer C.free(unsafe.Pointer(name))
	check(C.coppiz_init(path, name))
	var h *C.coppiz_handle
	check(C.coppiz_open(path, name, &h))
	payload := []byte("embedded\x00go\n")
	var id C.coppiz_id
	check(C.coppiz_append(h, (*C.uint8_t)(&payload[0]), C.size_t(len(payload)), 0, &id))
	C.coppiz_close(h)
	check(C.coppiz_open(path, name, &h))
	defer C.coppiz_close(h)
	var rec C.coppiz_record
	check(C.coppiz_next(h, 0, 0, 0, &rec))
	if rec.seq != 1 || rec.id != id ||
		!bytes.Equal(payload, C.GoBytes(unsafe.Pointer(rec.data), C.int(rec.len))) {
		panic("read did not round-trip")
	}
	check(C.coppiz_next(h, rec.epoch, rec.seq, 0, &rec))
	if rec.seq != 0 {
		panic("duplicate record")
	}
}
