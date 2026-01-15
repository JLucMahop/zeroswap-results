#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>
#include <time.h>
#include <pthread.h>
#include <sys/mman.h>

void usage(const char *progname) {
    printf("Usage: %s <memory_size_in_MB>\n", progname);
    exit(EXIT_FAILURE);
}

typedef struct {
    char *start;
    size_t size;
} ThreadData;

void *write_memory(void *arg) {
    ThreadData *data = (ThreadData *)arg;
    size_t page_size = sysconf(_SC_PAGESIZE);

    for (size_t i = 0; i < data->size; i += page_size) {
        data->start[i] = (char)(rand() % 2048);
    }

    return NULL;
}

int main(int argc, char *argv[]) {
    if (argc != 2) {
        usage(argv[0]);
    }

    size_t mem_size_mb = strtoul(argv[1], NULL, 10);
    if (mem_size_mb == 0) {
        printf("Invalid memory size. Must be a positive number.\n");
        usage(argv[0]);
    }

    size_t mem_size = mem_size_mb * 1024 * 1024 * 1024;

    char *memory = (char *)malloc(mem_size);
    if (memory == NULL) {
        perror("malloc failed");
        exit(EXIT_FAILURE);
    }
    if (mlock(memory, mem_size) != 0) {
        perror("mlock failed");
        free(memory);
        return 1;
    } 
    //printf("Allocated %zu GB of memory. Writing random values to all of it...\n", mem_size_mb);

    srand(time(NULL));

    clock_t start_time = clock();

    int num_threads = 4;
    pthread_t threads[num_threads];
    ThreadData thread_data[num_threads];

    size_t chunk_size = mem_size / num_threads;
    for (int i = 0; i < num_threads; i++) {
        thread_data[i].start = memory + i * chunk_size;
        thread_data[i].size = (i == num_threads - 1) ? (mem_size - i * chunk_size) : chunk_size;
        pthread_create(&threads[i], NULL, write_memory, &thread_data[i]);
    }

    for (int i = 0; i < num_threads; i++) {
        pthread_join(threads[i], NULL);
    }

    clock_t end_time = clock();

    double elapsed_time = (double)(end_time - start_time) / CLOCKS_PER_SEC;
    //printf("Memory written. Time taken to fill memory: %.2f seconds.\n", elapsed_time);

   // printf("Memory written. Blocking now.\n");
FILE *fp;

    // Open the file for appending (create if it doesn't exist)
    fp = fopen("/mnt/sdb/logs/app_host.log", "a");
    if (fp == NULL) {
        perror("Failed to open file");
        return EXIT_FAILURE;
    }

    // Write the line
    if (fprintf(fp, "Memory written. Blocking now.\n") < 0) {
        perror("Failed to write to file");
        fclose(fp);
        return EXIT_FAILURE;
    }

    // Ensure data is flushed to disk
    if (fflush(fp) != 0) {
        perror("Failed to flush file");
        fclose(fp);
        return EXIT_FAILURE;
    }

    // Optional: close the file
    fclose(fp);

    while (1) {
        sleep(1);
    }

    // Unlock the memory when done
    if (munlock(memory, mem_size) != 0) {
        perror("munlock failed");
        free(memory);
        return 1;
    }

    free(memory);

    return 0;
}
