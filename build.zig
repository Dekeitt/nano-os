const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.resolveTargetQuery(.{
        .cpu_arch = .aarch64,
        .os_tag = .freestanding,
        .abi = .none,
        .cpu_model = .{ .explicit = &std.Target.aarch64.cpu.cortex_a53 },
    });
    const optimize = b.option(std.builtin.OptimizeMode, "optimize", "Modo de compilación (por defecto ReleaseSmall)") orelse .ReleaseSmall;

    const gpu_optimized = b.option(bool, "gpu-optimized", "Daño gráfico preciso en escritorio persistente") orelse true;
    const gpu_benchmark = b.option(bool, "gpu-benchmark", "Instrumentar raster y transferencias GPU") orelse false;
    const gpu_irq = b.option(bool, "gpu-irq", "Espera GPU por IRQ con plazo en escritorio persistente") orelse true;
    const gpu_wait_benchmark = b.option(bool, "gpu-wait-benchmark", "Instrumentar espera de cada comando GPU") orelse false;
    const gpu_timeout_probe = b.option(bool, "gpu-timeout-probe", "Probe GPU: publicar transferencia sin notificar") orelse false;
    if (gpu_timeout_probe and !gpu_irq) @panic("gpu-timeout-probe requires gpu-irq");
    const block_irq = b.option(bool, "block-irq", "Esperar VirtIO Block mediante IRQ y plazo en escritorio persistente") orelse true;
    const block_benchmark = b.option(bool, "block-benchmark", "Instrumentar espera de bloque") orelse false;
    const block_timeout_probe = b.option(bool, "block-timeout-probe", "Prueba aislada: publicar una lectura sin notificar el dispositivo") orelse false;
    if (block_timeout_probe and !block_irq) @panic("block-timeout-probe requires block-irq");
    const idle_tickless = b.option(bool, "idle-tickless", "Suspender tick periódico durante reposo del escritorio IRQ") orelse true;
    const idle_benchmark = b.option(bool, "idle-benchmark", "Instrumentar reposo y comprobar preempción EL0") orelse false;
    const input_irq = b.option(bool, "input-irq", "Entrada por IRQ en escritorio persistente") orelse true;
    const input_benchmark = b.option(bool, "input-benchmark", "Instrumentar entrada y presentación para A/B") orelse false;
    const storage_benchmark = b.option(bool, "storage-benchmark", "Instrumentar solo el perfil FAT16 para el benchmark A/B") orelse false;
    const reclaim_boot = b.option(bool, "reclaim-boot", "Reutilizar el hueco DTB del arranque directo QEMU") orelse true;
    const boot_benchmark = b.option(bool, "boot-benchmark", "Medir saneado y construcción de tablas iniciales") orelse false;
    // El memset de compiler_rt en Small escribe byte a byte; mem.S, bloques de 64 B.
    const mem_asm = b.option(bool, "mem-asm", "memset/memcpy por bloques en ensamblador; false usa compiler_rt (referencia A/B)") orelse true;
    // Solo compensa sin mem.S: medido en H24 contra el memset de compiler_rt.
    const boot_scrub_words = b.option(bool, "boot-scrub-words", "Sanear DTB con stores alineados de 64 bits") orelse (optimize == .ReleaseSmall and !mem_asm);
    const boot_map_bitmap = b.option(bool, "boot-map-bitmap", "Comprobar continuidad y reservas por palabras del bitmap") orelse true;
    const preempt_probe = b.option(bool, "preempt-probe", "La calculadora espera un tick al arrancar para forzar una preempción (autoprueba)") orelse (!input_irq or idle_benchmark);
    const symbols = b.option(bool, "symbols", "Conservar símbolos del kernel para perfilar o desensamblar") orelse false;
    const pmm_run_words = b.option(bool, "pmm-run-words", "Asignar y liberar tramos por palabras del bitmap") orelse true;
    const pmm_benchmark = b.option(bool, "pmm-benchmark", "Medir tramos del PMM antes de iniciar el escritorio") orelse false;
    const kernel = makeKernel(b, target, optimize, reclaim_boot, boot_benchmark, boot_scrub_words, boot_map_bitmap, pmm_run_words, pmm_benchmark, false, false, false, false, false, false, false, false, false, false, false, false, false, false, false, false, false, false, false, false, false);
    const probe_kernel = makeKernel(b, target, optimize, reclaim_boot, boot_benchmark, boot_scrub_words, boot_map_bitmap, pmm_run_words, pmm_benchmark, true, false, false, false, false, false, false, false, false, false, false, false, false, false, false, false, false, false, false, false, false);
    // Compilar un ELF de usuario real, independiente del kernel.
    const app = makeApp(b, target);
    const embed = b.addSystemCommand(&.{ "python3", "tests/embed_elf.py" });
    embed.addArtifactArg(app);
    probe_kernel.root_module.addAssemblyFile(embed.addOutputFileArg("process_image.S"));
    b.installArtifact(kernel);
    const shell_kernel = makeKernel(b, target, optimize, reclaim_boot, boot_benchmark, boot_scrub_words, boot_map_bitmap, pmm_run_words, pmm_benchmark, false, true, false, false, false, false, false, false, false, false, false, false, false, false, false, false, false, false, false, false, false);
    for ([_]struct { name: []const u8, source: []const u8, symbol: []const u8 }{
        .{ .name = "shell", .source = "apps/shell/main.zig", .symbol = "nano_shell_image" },
        .{ .name = "demo", .source = "apps/demo/main.zig", .symbol = "nano_demo_image" },
    }) |program| {
        const image = makeProgram(b, target, program.name, program.source, "apps/shell/linker.ld");
        const embed_program = b.addSystemCommand(&.{ "python3", "tests/embed_elf.py" });
        embed_program.addArtifactArg(image);
        const assembly = embed_program.addOutputFileArg("image.S");
        embed_program.addArg(program.symbol);
        shell_kernel.root_module.addAssemblyFile(assembly);
    }
    const ipc_kernel = makeKernel(b, target, optimize, reclaim_boot, boot_benchmark, boot_scrub_words, boot_map_bitmap, pmm_run_words, pmm_benchmark, false, false, true, false, false, false, false, false, false, false, false, false, false, false, false, false, false, false, false, false, false);
    const ipc_app = makeProgram(b, target, "ipc", "apps/ipc/main.zig", "apps/shell/linker.ld");
    const ipc_embed = b.addSystemCommand(&.{ "python3", "tests/embed_elf.py" });
    ipc_embed.addArtifactArg(ipc_app);
    const ipc_assembly = ipc_embed.addOutputFileArg("ipc_image.S");
    ipc_embed.addArg("nano_ipc_image");
    ipc_kernel.root_module.addAssemblyFile(ipc_assembly);
    const ipc_install = b.addInstallArtifact(ipc_kernel, .{});
    b.step("ipc-image", "Instalar el kernel de IPC experimental").dependOn(&ipc_install.step);
    const gfx_kernel = makeKernel(b, target, optimize, reclaim_boot, boot_benchmark, boot_scrub_words, boot_map_bitmap, pmm_run_words, pmm_benchmark, false, false, false, true, false, false, false, false, false, false, false, false, false, false, false, false, false, false, false, false, false);
    const gfx_install = b.addInstallArtifact(gfx_kernel, .{});
    b.step("graphics-image", "Instalar el kernel gráfico de demostración").dependOn(&gfx_install.step);
    const gfx_run = b.addSystemCommand(&.{
        "qemu-system-aarch64", "-machine", "virt-8.2,virtualization=off,secure=off,gic-version=2",
        "-cpu", "cortex-a53", "-smp", "1", "-m", "32M", "-nic", "none",
        "-global", "virtio-mmio.force-legacy=false", "-device", "virtio-gpu-device",
        "-monitor", "none", "-serial", "stdio", "-no-reboot", "-kernel",
    });
    gfx_run.addArtifactArg(gfx_kernel);
    gfx_run.stdio = .inherit;
    b.step("graphics", "Mostrar la escena original NanoOS con VirtIO GPU").dependOn(&gfx_run.step);
    const desktop_kernel = makeKernel(b, target, optimize, reclaim_boot, boot_benchmark, boot_scrub_words, boot_map_bitmap, pmm_run_words, pmm_benchmark, false, false, false, true, true, false, false, false, false, false, false, false, false, false, false, false, false, false, false, false, false);
    const desktop_app = makeProgram(b, target, "desktop", "apps/desktop/main.zig", "apps/shell/linker.ld");
    const desktop_embed = b.addSystemCommand(&.{ "python3", "tests/embed_elf.py" });
    desktop_embed.addArtifactArg(desktop_app);
    const desktop_assembly = desktop_embed.addOutputFileArg("desktop_image.S");
    desktop_embed.addArg("nano_desktop_image");
    desktop_kernel.root_module.addAssemblyFile(desktop_assembly);
    const desktop_install = b.addInstallArtifact(desktop_kernel, .{});
    b.step("desktop-image", "Instalar el kernel con compositor EL0").dependOn(&desktop_install.step);
    const desktop_run = b.addSystemCommand(&.{
        "qemu-system-aarch64", "-machine", "virt-8.2,virtualization=off,secure=off,gic-version=2",
        "-cpu", "cortex-a53", "-smp", "1", "-m", "32M", "-nic", "none",
        "-global", "virtio-mmio.force-legacy=false", "-device", "virtio-gpu-device",
        "-device", "virtio-keyboard-device", "-device", "virtio-mouse-device",
        "-monitor", "none", "-serial", "stdio", "-no-reboot", "-kernel",
    });
    desktop_run.addArtifactArg(desktop_kernel);
    desktop_run.stdio = .inherit;
    b.step("desktop", "Arrancar el escritorio NanoOS").dependOn(&desktop_run.step);
    const apps_kernel = makeKernel(b, target, optimize, reclaim_boot, boot_benchmark, boot_scrub_words, boot_map_bitmap, pmm_run_words, pmm_benchmark, false, false, false, true, true, true, false, false, false, false, false, false, false, false, false, false, false, false, false, false, false);
    const persistent_kernel = makeKernel(b, target, optimize, reclaim_boot, boot_benchmark, boot_scrub_words, boot_map_bitmap, pmm_run_words, pmm_benchmark, false, false, false, true, true, true, false, false, true, input_irq, input_benchmark, gpu_optimized, gpu_benchmark, idle_tickless and input_irq, idle_benchmark and input_irq, block_irq, block_benchmark, block_timeout_probe, gpu_irq, gpu_wait_benchmark, gpu_timeout_probe);
    for ([_]*std.Build.Step.Compile{ apps_kernel, persistent_kernel }, 0..) |profile, mode| {
        const persistent = mode == 1;
        for ([_]struct { name: []const u8, source: []const u8, symbol: []const u8 }{
            .{ .name = "gui", .source = "apps/gui/main.zig", .symbol = "nano_gui_image" },
            .{ .name = "editor", .source = "apps/gui/editor.zig", .symbol = "nano_editor_image" },
            .{ .name = "calculator", .source = "apps/gui/calculator.zig", .symbol = "nano_calculator_image" },
            .{ .name = "explorer", .source = "apps/gui/explorer.zig", .symbol = "nano_explorer_image" },
        }) |program| {
            const executable = makeProgram(b, target, if (persistent) b.fmt("{s}-disk", .{program.name}) else program.name, program.source, "apps/shell/linker.ld");
            const app_options = b.addOptions();
            app_options.addOption(bool, "persistent", persistent);
            app_options.addOption(bool, "preempt_probe", !persistent or preempt_probe);
            app_options.addOption(bool, "gpu_optimized", persistent and gpu_optimized);
            app_options.addOption(bool, "idle_benchmark", persistent and input_irq and idle_benchmark);
            if (std.mem.eql(u8, program.name, "gui")) executable.root_module.addImport("damage", b.createModule(.{.root_source_file=b.path("src/graphics/damage.zig"), .target=target, .optimize=.ReleaseSmall}));
            executable.root_module.addOptions("gui_options", app_options);
            const embed_program = b.addSystemCommand(&.{ "python3", "tests/embed_elf.py" });
            embed_program.addArtifactArg(executable);
            const assembly = embed_program.addOutputFileArg("image.S");
            embed_program.addArg(program.symbol);
            profile.root_module.addAssemblyFile(assembly);
        }
    }
    const persistent_install = b.addInstallArtifact(persistent_kernel, .{});
    b.step("persistent-image", "Instalar NanoOS gráfico con FAT16 persistente").dependOn(&persistent_install.step);
    const persistent_run = b.addSystemCommand(&.{ "python3", "tests/persistent_demo.py" });
    persistent_run.addArtifactArg(persistent_kernel);
    persistent_run.stdio = .inherit;
    b.step("persistent", "Escritorio FAT16 con imagen temporal desechable").dependOn(&persistent_run.step);
    const apps_install = b.addInstallArtifact(apps_kernel, .{});
    b.step("apps-image", "Instalar NanoOS con aplicaciones independientes").dependOn(&apps_install.step);
    const apps_run = b.addSystemCommand(&.{
        "qemu-system-aarch64", "-machine", "virt-8.2,virtualization=off,secure=off,gic-version=2",
        "-cpu", "cortex-a53", "-smp", "1", "-m", "32M", "-nic", "none",
        "-global", "virtio-mmio.force-legacy=false", "-device", "virtio-gpu-device",
        "-device", "virtio-keyboard-device", "-device", "virtio-mouse-device",
        "-monitor", "none", "-serial", "stdio", "-no-reboot", "-kernel",
    });
    apps_run.addArtifactArg(apps_kernel);
    apps_run.stdio = .inherit;
    b.step("apps", "Arrancar las aplicaciones gráficas EL0").dependOn(&apps_run.step);
    const storage_kernel = makeKernel(b, target, optimize, reclaim_boot, boot_benchmark, boot_scrub_words, boot_map_bitmap, pmm_run_words, pmm_benchmark, false, false, false, false, false, false, true, storage_benchmark, false, false, false, false, false, false, false, false, false, false, false, false, false);
    const storage_app = makeProgram(b, target, "storage", "apps/storage/main.zig", "apps/shell/linker.ld");
    const storage_embed = b.addSystemCommand(&.{ "python3", "tests/embed_elf.py" });
    storage_embed.addArtifactArg(storage_app);
    const storage_assembly = storage_embed.addOutputFileArg("storage_image.S");
    storage_embed.addArg("nano_storage_image");
    storage_kernel.root_module.addAssemblyFile(storage_assembly);
    const storage_install = b.addInstallArtifact(storage_kernel, .{});
    b.step("storage-image", "Instalar el kernel FAT16 experimental").dependOn(&storage_install.step);
    const storage_run = b.addSystemCommand(&.{ "python3", "tests/storage_demo.py" });
    storage_run.addArtifactArg(storage_kernel);
    storage_run.stdio = .inherit;
    b.step("storage", "Arrancar shell FAT16 con imagen desechable").dependOn(&storage_run.step);
    const shell_install = b.addInstallArtifact(shell_kernel, .{});
    b.step("shell-image", "Instalar el kernel interactivo independiente").dependOn(&shell_install.step);
    const shell_run = b.addSystemCommand(&.{
        "qemu-system-aarch64", "-machine", "virt-8.2,virtualization=off,secure=off,gic-version=2",
        "-cpu", "cortex-a53", "-smp", "1", "-m", "32M", "-nic", "none",
        "-display", "none", "-monitor", "none", "-serial", "stdio", "-no-reboot", "-kernel",
    });
    shell_run.addArtifactArg(shell_kernel);
    b.step("shell", "Arrancar la shell EL0 por consola serie").dependOn(&shell_run.step);


    for ([_]*std.Build.Step.Compile{ kernel, probe_kernel, shell_kernel, ipc_kernel, gfx_kernel, desktop_kernel, apps_kernel, persistent_kernel, storage_kernel }) |image| {
        if (mem_asm) image.root_module.addAssemblyFile(b.path("src/arch/aarch64/mem.S"));
        if (symbols) image.root_module.strip = false;
    }

    const run = b.addSystemCommand(&.{
        "qemu-system-aarch64",
        "-machine", "virt-8.2,virtualization=off,secure=off,gic-version=2",
        "-cpu", "cortex-a53",
        "-smp", "1",
        "-m", "32M",
        "-nic", "none",
        "-display", "none",
        "-monitor", "none",
        "-serial", "stdio",
        "-no-reboot",
        "-kernel",
    });
    run.addArtifactArg(kernel);
    b.step("run", "Arrancar NanoOS e imprimir por consola serie").dependOn(&run.step);

    const check = b.addSystemCommand(&.{ "python3", "tests/check_elf.py" });
    check.addArtifactArg(kernel);
    b.step("check", "Validar el ELF AArch64 sin ejecutar QEMU").dependOn(&check.step);

    const unit = b.step("unit", "Pruebas nativas del DTB, PMM, MMU, heap, scheduler, protocolo EL0, syscalls, ELF y VFS");
    for ([_][]const u8{ "src/memory/fdt.zig", "src/memory/pmm.zig", "src/memory/boot_scrub.zig", "src/memory/paging.zig", "src/memory/heap.zig", "src/scheduler/table.zig", "src/user/protocol.zig", "src/test_vfs.zig", "src/user/elf.zig", "apps/shell/line.zig", "src/ipc/mailbox.zig", "src/graphics/raster.zig", "src/graphics/damage.zig", "src/drivers/clock_math.zig", "src/graphics/desktop_abi.zig", "apps/desktop/model.zig", "src/ipc/star.zig", "apps/gui/protocol.zig", "apps/gui/editor_model.zig", "apps/gui/note_model.zig", "apps/gui/calc_model.zig", "src/fs/test_fat.zig" }) |source| {
        const tests = b.addTest(.{ .root_module = b.createModule(.{
            .root_source_file = b.path(source),
            .target = b.graph.host,
            .optimize = .Debug,
        }) });
        const execute = b.addRunArtifact(tests);
        unit.dependOn(&execute.step);
    }
    const test_step = b.step("test", "Validar ELF, MMU, PMM, heap, scheduler, EL0, syscalls, procesos ELF, VFS, excepciones e IRQ");
    test_step.dependOn(unit);
    const probe_check = b.addSystemCommand(&.{ "python3", "tests/check_elf.py" });
    probe_check.addArtifactArg(probe_kernel);
    const normal = b.addSystemCommand(&.{ "python3", "tests/boot_smoke.py" });
    normal.addArtifactArg(kernel);
    normal.addArgs(&.{ "32", "normal" });
    normal.step.dependOn(&check.step);
    test_step.dependOn(&normal.step);

    const shell_check = b.addSystemCommand(&.{ "python3", "tests/check_elf.py" });
    shell_check.addArtifactArg(shell_kernel);
    const ipc_check = b.addSystemCommand(&.{ "python3", "tests/check_elf.py" });
    ipc_check.addArtifactArg(ipc_kernel);
    const gfx_check = b.addSystemCommand(&.{ "python3", "tests/check_elf.py" });
    gfx_check.addArtifactArg(gfx_kernel);
    const desktop_check = b.addSystemCommand(&.{ "python3", "tests/check_elf.py" });
    desktop_check.addArtifactArg(desktop_kernel);
    const apps_check = b.addSystemCommand(&.{ "python3", "tests/check_elf.py" });
    apps_check.addArtifactArg(apps_kernel);
    const persistent_check = b.addSystemCommand(&.{ "python3", "tests/check_elf.py" });
    persistent_check.addArtifactArg(persistent_kernel);
    const storage_check = b.addSystemCommand(&.{ "python3", "tests/check_elf.py" });
    storage_check.addArtifactArg(storage_kernel);
    for ([_][]const u8{ "32", "64" }) |memory| {
        const persistent_smoke = b.addSystemCommand(&.{ "python3", "tests/persistent_smoke.py" });
        persistent_smoke.addArtifactArg(persistent_kernel);
        persistent_smoke.addArg(memory);
        persistent_smoke.step.dependOn(&persistent_check.step);
        test_step.dependOn(&persistent_smoke.step);
        const storage_smoke = b.addSystemCommand(&.{ "python3", "tests/storage_smoke.py" });
        storage_smoke.addArtifactArg(storage_kernel);
        storage_smoke.addArg(memory);
        storage_smoke.step.dependOn(&storage_check.step);
        test_step.dependOn(&storage_smoke.step);
        const apps_smoke = b.addSystemCommand(&.{ "python3", "tests/apps_smoke.py" });
        apps_smoke.addArtifactArg(apps_kernel);
        apps_smoke.addArg(memory);
        apps_smoke.step.dependOn(&apps_check.step);
        test_step.dependOn(&apps_smoke.step);
        const desktop_smoke = b.addSystemCommand(&.{ "python3", "tests/desktop_smoke.py" });
        desktop_smoke.addArtifactArg(desktop_kernel);
        desktop_smoke.addArg(memory);
        desktop_smoke.step.dependOn(&desktop_check.step);
        test_step.dependOn(&desktop_smoke.step);
        const gfx_smoke = b.addSystemCommand(&.{ "python3", "tests/gfx_smoke.py" });
        gfx_smoke.addArtifactArg(gfx_kernel);
        gfx_smoke.addArg(memory);
        gfx_smoke.step.dependOn(&gfx_check.step);
        test_step.dependOn(&gfx_smoke.step);
        const ipc_smoke = b.addSystemCommand(&.{ "python3", "tests/ipc_smoke.py" });
        ipc_smoke.addArtifactArg(ipc_kernel);
        ipc_smoke.addArg(memory);
        ipc_smoke.step.dependOn(&ipc_check.step);
        test_step.dependOn(&ipc_smoke.step);
        const interactive = b.addSystemCommand(&.{ "python3", "tests/shell_smoke.py" });
        interactive.addArtifactArg(shell_kernel);
        interactive.addArg(memory);
        interactive.step.dependOn(&shell_check.step);
        test_step.dependOn(&interactive.step);
        const smoke = b.addSystemCommand(&.{ "python3", "tests/boot_smoke.py" });
        smoke.addArtifactArg(probe_kernel);
        smoke.addArg(memory);
        smoke.step.dependOn(&probe_check.step);
        test_step.dependOn(&smoke.step);
    }
}

fn makeKernel(b: *std.Build, target: std.Build.ResolvedTarget, optimize: std.builtin.OptimizeMode, reclaim_boot: bool, boot_benchmark: bool, boot_scrub_words: bool, boot_map_bitmap: bool, pmm_run_words: bool, pmm_benchmark: bool, probes: bool, shell: bool, ipc: bool, graphics: bool, desktop: bool, apps: bool, storage: bool, storage_benchmark: bool, apps_disk: bool, input_irq: bool, input_benchmark: bool, gpu_optimized: bool, gpu_benchmark: bool, idle_tickless: bool, idle_benchmark: bool, block_irq: bool, block_benchmark: bool, block_timeout_probe: bool, gpu_irq: bool, gpu_wait_benchmark: bool, gpu_timeout_probe: bool) *std.Build.Step.Compile {
    const module = b.createModule(.{
        .root_source_file = b.path("src/kernel.zig"),
        .target = target,
        .optimize = optimize,
        .single_threaded = true,
        .stack_protector = false,
        .stack_check = false,
        .pic = false,
        .unwind_tables = .none,
    });
    const options = b.addOptions();
    options.addOption(bool, "reclaim_boot", reclaim_boot);
    options.addOption(bool, "boot_benchmark", boot_benchmark);
    options.addOption(bool, "boot_scrub_words", boot_scrub_words);
    options.addOption(bool, "boot_map_bitmap", boot_map_bitmap);
    options.addOption(bool, "pmm_run_words", pmm_run_words);
    options.addOption(bool, "pmm_benchmark", pmm_benchmark);
    options.addOption(bool, "probes", probes);
    options.addOption(bool, "shell", shell);
    options.addOption(bool, "ipc", ipc);
    options.addOption(bool, "graphics", graphics);
    options.addOption(bool, "desktop", desktop);
    options.addOption(bool, "apps", apps);
    options.addOption(bool, "apps_disk", apps_disk);
    options.addOption(bool, "input_irq", input_irq);
    options.addOption(bool, "input_benchmark", input_benchmark);
    options.addOption(bool, "gpu_optimized", gpu_optimized);
    options.addOption(bool, "gpu_benchmark", gpu_benchmark);
    options.addOption(bool, "gpu_irq", gpu_irq);
    options.addOption(bool, "gpu_wait_benchmark", gpu_wait_benchmark);
    options.addOption(bool, "gpu_timeout_probe", gpu_timeout_probe);
    options.addOption(bool, "idle_tickless", idle_tickless);
    options.addOption(bool, "idle_benchmark", idle_benchmark);
    options.addOption(bool, "block_irq", block_irq);
    options.addOption(bool, "block_benchmark", block_benchmark);
    options.addOption(bool, "block_timeout_probe", block_timeout_probe);
    options.addOption(bool, "storage", storage);
    options.addOption(bool, "storage_benchmark", storage_benchmark);
    module.addOptions("boot_options", options);
    module.addAssemblyFile(b.path("src/arch/aarch64/boot.S"));
    module.addAssemblyFile(b.path("src/arch/aarch64/cpu.S"));
    if (storage or apps_disk or storage_benchmark or input_benchmark or boot_benchmark or pmm_benchmark) module.addAssemblyFile(b.path("src/arch/aarch64/bench_counter.S"));
    module.addAssemblyFile(b.path("src/arch/aarch64/vectors.S"));
    if (probes) {
        module.addAssemblyFile(b.path("src/arch/aarch64/scheduler_probe.S"));
    }
    if (probes or shell or ipc or desktop or storage) module.addAssemblyFile(b.path("src/arch/aarch64/user_probe.S"));

    const kernel = b.addExecutable(.{
        .name = if (probes) "nano-probe.elf" else if (shell) "nano-shell.elf" else if (ipc) "nano-ipc.elf" else if (storage) "nano-storage.elf" else if (apps_disk) "nano-persistent.elf" else if (apps) "nano-apps.elf" else if (desktop) "nano-desktop.elf" else if (graphics) "nano-gfx.elf" else "nano.elf",
        .root_module = module,
        .linkage = .static,
    });
    kernel.entry = .{ .symbol_name = "_start" };
    kernel.pie = false;
    kernel.link_gc_sections = true;
    kernel.link_z_max_page_size = 4096;
    kernel.setLinkerScript(b.path("src/arch/aarch64/linker.ld"));
    return kernel;

}


fn makeApp(b: *std.Build, target: std.Build.ResolvedTarget) *std.Build.Step.Compile {
    const app = makeProgram(b, target, "hello", "apps/hello/main.zig", "apps/hello/linker.ld");
    b.installArtifact(app);
    return app;
}

fn makeProgram(b: *std.Build, target: std.Build.ResolvedTarget, name: []const u8, source: []const u8, linker: []const u8) *std.Build.Step.Compile {
    const module = b.createModule(.{
        .root_source_file = b.path(source),
        .target = target,
        .optimize = .ReleaseSmall,
        .single_threaded = true,
        .stack_check = false,
        .stack_protector = false,
        .strip = true,
        .pic = false,
        .unwind_tables = .none,
    });
    module.addAssemblyFile(b.path("apps/hello/syscall.S"));
    module.addAssemblyFile(b.path("src/arch/aarch64/mem.S"));
    const app = b.addExecutable(.{
        .name = b.fmt("{s}.elf", .{name}),
        .root_module = module,
        .linkage = .static,
    });
    app.entry = .{ .symbol_name = "_start" };
    app.pie = false;
    app.link_gc_sections = true;
    // El cargador copia cada segmento a marcos propios: basta alinear a 16 los
    // offsets del archivo. Con 4096 el relleno triplicaba la imagen embebida.
    app.link_z_max_page_size = 16;
    app.setLinkerScript(b.path(linker));
    return app;
}
