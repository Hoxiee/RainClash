package com.rainclash.core;

interface ICoreBytesCallback {
    void onResult(in byte[] data);

    void onError(String message);
}
