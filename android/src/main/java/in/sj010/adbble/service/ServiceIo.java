package in.sj010.adbble.service;

import java.util.concurrent.ExecutorService;

final class ServiceIo {
    private ServiceIo() {
    }

    static void runOnIo(ExecutorService ioExecutor, Runnable task) {
        if (ioExecutor == null || ioExecutor.isShutdown()) return;
        try {
            ioExecutor.execute(task);
        } catch (java.util.concurrent.RejectedExecutionException ignored) {
        }
    }
}
