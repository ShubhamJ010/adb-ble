package in.sj010.adbble;

import java.util.concurrent.ExecutorService;
import java.util.concurrent.LinkedBlockingQueue;
import java.util.concurrent.ThreadPoolExecutor;
import java.util.concurrent.TimeUnit;

/** Shared bounded pool factory; core threads exit after 60 s idle. */
public final class IdlePool {
    private static final long IDLE_TIMEOUT_SECONDS = 60L;

    private IdlePool() {
    }

    public static ExecutorService fixed(int threads) {
        ThreadPoolExecutor exec = new ThreadPoolExecutor(
                threads, threads, IDLE_TIMEOUT_SECONDS, TimeUnit.SECONDS,
                new LinkedBlockingQueue<>());
        exec.allowCoreThreadTimeOut(true);
        return exec;
    }
}
