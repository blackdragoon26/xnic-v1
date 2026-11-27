/* SPDX-License-Identifier: GPL-2.0-only */
#undef TRACE_SYSTEM
#define TRACE_SYSTEM xnic

#if !defined(_XNIC_TRACE_H) || defined(TRACE_HEADER_MULTI_READ)
#define _XNIC_TRACE_H

#include <linux/if.h>
#include <linux/string.h>
#include <linux/tracepoint.h>

#include "xnic_e1000.h"

TRACE_EVENT(xnic_tx_submit,
	TP_PROTO(const char *devname, u16 index, u16 len, u16 unused),
	TP_ARGS(devname, index, len, unused),
	TP_STRUCT__entry(
		__array(char, devname, IFNAMSIZ)
		__field(u16, index)
		__field(u16, len)
		__field(u16, unused)
	),
	TP_fast_assign(
		strscpy(__entry->devname, devname, IFNAMSIZ);
		__entry->index = index;
		__entry->len = len;
		__entry->unused = unused;
	),
	TP_printk("dev=%s idx=%u len=%u unused=%u",
		  __entry->devname, __entry->index, __entry->len,
		  __entry->unused)
);

TRACE_EVENT(xnic_rx_complete,
	TP_PROTO(const char *devname, u16 index, u16 len, u8 status, u8 errors),
	TP_ARGS(devname, index, len, status, errors),
	TP_STRUCT__entry(
		__array(char, devname, IFNAMSIZ)
		__field(u16, index)
		__field(u16, len)
		__field(u8, status)
		__field(u8, errors)
	),
	TP_fast_assign(
		strscpy(__entry->devname, devname, IFNAMSIZ);
		__entry->index = index;
		__entry->len = len;
		__entry->status = status;
		__entry->errors = errors;
	),
	TP_printk("dev=%s idx=%u len=%u status=0x%02x errors=0x%02x",
		  __entry->devname, __entry->index, __entry->len,
		  __entry->status, __entry->errors)
);

TRACE_EVENT(xnic_reset,
	TP_PROTO(const char *devname, u8 reason),
	TP_ARGS(devname, reason),
	TP_STRUCT__entry(
		__array(char, devname, IFNAMSIZ)
		__field(u8, reason)
	),
	TP_fast_assign(
		strscpy(__entry->devname, devname, IFNAMSIZ);
		__entry->reason = reason;
	),
	TP_printk("dev=%s reason=%u", __entry->devname, __entry->reason)
);

#endif /* _XNIC_TRACE_H */

#undef TRACE_INCLUDE_PATH
#define TRACE_INCLUDE_PATH .
#undef TRACE_INCLUDE_FILE
#define TRACE_INCLUDE_FILE xnic_trace
#include <trace/define_trace.h>
