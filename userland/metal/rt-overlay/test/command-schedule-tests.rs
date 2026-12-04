
    /// A batch of committed command buffers: every scheduled handler observes at least one
    /// submission, so none ran at hold or stage time before `vkQueueSubmit2`.
    #[test]
    fn every_device_schedules_a_batch_only_after_submit() {
        each_device("command_batch_scheduled", |name, _, device| {
            let mut arena = Arena::new(&device);
            let written = arena.buffer();
            let queue = queue(&device);
            let before = device.counters().metrics().submissions;
            let seen = Arc::new(Mutex::new(Vec::<u64>::new()));
            let mut batch = Vec::new();
            for i in 0..8u32 {
                let command_buffer = queue.command_buffer().expect("a command buffer");
                fill(&command_buffer, &written, i);
                let (seen_in, counters) = (Arc::clone(&seen), device.counters().clone());
                command_buffer
                    .add_scheduled_handler(move |_| {
                        lock(&seen_in).push(counters.metrics().submissions);
                    })
                    .expect("a handler");
                command_buffer.commit().expect("a commit");
                batch.push(command_buffer);
            }
            for command_buffer in &batch {
                command_buffer
                    .wait_until_scheduled()
                    .expect("wait_until_scheduled");
            }
            let observed = lock(&seen);
            assert_eq!(observed.len(), batch.len(), "{name}: every handler ran");
            assert!(
                observed.iter().all(|&n| n > before),
                "{name}: a scheduled handler ran before vkQueueSubmit2: {observed:?} <= {before}"
            );
            drop(observed);
            finished(name, &batch[0]);
            drop(batch);
            drop((queue, written, arena, device));
        });
    }

    /// An empty command buffer has no submission of its own; its scheduled handler still runs,
    /// exactly once, and `wait_until_scheduled` returns.
    #[test]
    fn every_device_schedules_an_empty_command_buffer_once() {
        each_device("command_empty_scheduled", |name, _, device| {
            let queue = queue(&device);
            let count = Arc::new(AtomicUsize::new(0));
            let command_buffer = queue.command_buffer().expect("a command buffer");
            let counted = Arc::clone(&count);
            command_buffer
                .add_scheduled_handler(move |_| {
                    counted.fetch_add(1, Ordering::SeqCst);
                })
                .expect("a handler");
            command_buffer.commit().expect("a commit");
            command_buffer
                .wait_until_scheduled()
                .expect("wait_until_scheduled");
            assert_eq!(count.load(Ordering::SeqCst), 1, "{name}: exactly one schedule");
            assert!(
                matches!(
                    command_buffer.status(),
                    CommandBufferStatus::Scheduled | CommandBufferStatus::Completed
                ),
                "{name}: {:?}",
                command_buffer.status()
            );
            drop((command_buffer, queue, device));
        });
    }

    /// The scheduled handler runs before the completed handler of the same command buffer.
    #[test]
    fn every_device_runs_scheduled_before_completed_handlers() {
        each_device("command_handler_order", |name, _, device| {
            let mut arena = Arena::new(&device);
            let written = arena.buffer();
            let queue = queue(&device);
            let order = Arc::new(Mutex::new(Vec::<&'static str>::new()));
            let command_buffer = queue.command_buffer().expect("a command buffer");
            fill(&command_buffer, &written, 3);
            let scheduled = Arc::clone(&order);
            command_buffer
                .add_scheduled_handler(move |_| lock(&scheduled).push("scheduled"))
                .expect("a handler");
            let completed = Arc::clone(&order);
            command_buffer
                .add_completed_handler(move |_| lock(&completed).push("completed"))
                .expect("a handler");
            command_buffer.commit().expect("a commit");
            command_buffer
                .wait_until_scheduled()
                .expect("wait_until_scheduled");
            finished(name, &command_buffer);
            assert_eq!(*lock(&order), vec!["scheduled", "completed"], "{name}");
            assert_eq!(word(&written), 3, "{name}: the write done");
            drop((command_buffer, queue));
            drop((written, arena, device));
        });
    }
