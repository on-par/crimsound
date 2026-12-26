// What an app's own C code may want of link.m. The rest is called from Blood: see link.blood.
#pragma once
#include <stdint.h>

// Called on another thread whenever there is something new: Macs, a message, or the connection's state.
void crl_on_news(void (*tell)(void));

// While the app is out of sight: the connection ends and the search stops, and with 0 the search goes on again.
void crl_rest(uint32_t on);

// 1 while it connects, 2 when it is connected, 0 or less when it is not.
int32_t crl_state(void);
