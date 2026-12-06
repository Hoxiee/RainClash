package com.rainclash.core;

oneway interface ICoreEventListener {
    void onEvent(in byte[] data);
}
