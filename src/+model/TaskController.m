classdef TaskController < handle

    %---------------------------------------------------------------------%
    % ## model.TaskController ##
    %
    % Esse objeto é responsável pelo controle da execução das tarefas do
    % appColeta (model.Task), buscando garantir que os tempos de revisita
    % sejam respeitados e que sejam gerenciados os erros da execução,
    % iniciando tentativas de reconexão de instrumento, caso necessário.
    %
    % Essa classe substitui a lógica que estava anteriormente implementada
    % em "winAppColeta_exported.m" (método "RegularTask_MainLoop" e as
    % funções "RegularTask_*" diretamente relacionadas a ele).
    %
    % Comunicação com a UI: ao invés de manipular diretamente componentes
    % gráficos, o controller dispara eventos (StatusChanged, TasksChanged,
    % BandDataAcquired, GpsUpdated, ErrorRaised, RevisitInfoChanged), aos
    % quais o app principal se inscreve.
    %
    % O acesso a recursos que não são de interface (bibliotecas de
    % instrumento, configurações gerais, diálogo de progresso) é feito por
    % meio da referência ao app ("App").
    %
    % API pública: apenas o construtor e "runLoop". Os métodos usados pelo
    % fluxo de restauração/edição manual de tarefas em
    % "winAppColeta_exported.m" (reconexão de tarefas persistidas e reação
    % a ações do usuário na tabela) permanecem restritos às classes amigas
    % "winAppColeta_exported" e "winAppColeta" por meio de
    % "Access = {?winAppColeta_exported, ?winAppColeta}".
    %
    % app.TaskController = model.TaskController(app);
    %---------------------------------------------------------------------%

    events
        StatusChanged                                                       % (TaskId) Tarefa mudou de estado (tabela precisa ser reconstruída).
        TasksChanged                                                        % Estado persistente da lista de tarefas precisa ser salvo.
        BandDataAcquired                                                    % (TaskId, BandId, Payload = maskTrigger) Novo traço adquirido.
        GpsUpdated                                                          % (TaskId, Payload = gpsData) Nova posição de GPS lida.
        ErrorRaised                                                         % (TaskId, Payload = 'Receiver' | 'GPS') Erro de aquisição.
        RevisitInfoChanged                                                  % Estimativa de tempo de revisita foi recalculada.
    end


    properties
        %-----------------------------------------------------------------%
        Tasks = model.Task.empty
        UDPPortArray = {}
    end


    properties
        %-----------------------------------------------------------------%
        RevisitInfo = []
        IsRunning (1,1) logical = false
    end


    properties (Access = private)
        %-----------------------------------------------------------------%
        App                                                                 % Handle to the owning winAppColeta_exported app.
        PendingStartTaskIdx (1,1) double = NaN
        PendingStartAttemptId (1,1) double = 0
        PendingStartAttemptCount (1,1) double = 0
        PendingStartCancelFcn = []
        PendingStartWatchdog = []
        PreconnectedStartTaskIdx (1,1) double = NaN
        PreconnectedStartHandle = []
    end


    methods
        %-----------------------------------------------------------------%
        function obj = TaskController(app)
            obj.App = app;
        end

        %-----------------------------------------------------------------%
        function runLoop(obj)
            % Antes de iniciar o loop de monitoração propriamente dito, é
            % dada a cada tarefa a chance de mudar de estado (ex.: "Na fila"
            % → "Em andamento", "Erro" → "Em andamento" numa nova tentativa).
            % Se nenhuma tarefa mudar de estado, não há o que monitorar e o
            % método retorna sem efeito.

            hasTaskToRun = false;
            for taskIdx = 1:numel(obj.Tasks)
                if updateTaskStatus(obj, taskIdx, 'routineCheck')
                    hasTaskToRun = true;
                    break
                end
            end

            if ~hasTaskToRun
                return
            end

            stop(obj.App.TaskSchedulerTimer)

            obj.IsRunning = true;
            isEditing = true;
            forceConfiguration = false;

            while obj.IsRunning
                numActiveTasks = sum(strcmp({obj.Tasks.Status}, 'Em andamento'));

                if isEditing
                    obj.RevisitInfo = util.TaskAnalysis.computeRevisitFactors(obj.Tasks);
                    notify(obj, 'RevisitInfoChanged')

                    forceConfiguration = (numActiveTasks == 1);

                    if isempty(obj.RevisitInfo.GlobalRevisitTime)
                        obj.IsRunning = false;
                        break
                    end

                    sweepCount = 0;
                    isEditing  = false;
                end

                sweepStartTic = tic;
                for taskIdx = 1:numel(obj.Tasks)
                    if updateTaskStatus(obj, taskIdx, 'routineCheck')
                        isEditing = true;
                        break
                    end

                    switch obj.Tasks(taskIdx).Status
                        case 'Cancelamento solicitado'
                            isEditing = true;
                            obj.Tasks(taskIdx).Status = 'Cancelada';
                            notify(obj, 'StatusChanged', model.TaskEventData(taskIdx))
                            break

                        case {'Na fila', 'Concluída', 'Cancelada', 'Erro'}
                            continue
                    end

                    isRegularTask = ~contains(obj.Tasks(taskIdx).TaskSpec.Type, 'PRÉVIA');

                    receiverHandle   = obj.Tasks(taskIdx).Connections.receiver;
                    udpPortHandle  = obj.Tasks(taskIdx).Connections.stream;
                    gpsHandle        = obj.Tasks(taskIdx).Connections.gps;
                    receiverDriver   = model.ReceiverDriver.create(obj.Tasks(taskIdx).TaskSpec.Receiver.Config, receiverHandle);

                    configMode  = true;

                    numBands = numel(obj.Tasks(taskIdx).Bands);
                    for bandIdx = 0:numBands
                        if strcmp(obj.Tasks(taskIdx).Status, 'Cancelamento solicitado')
                            break
                        end

                        revisitFactor = obj.RevisitInfo.Band(taskIdx).RevisitFactors(bandIdx+1);
                        if mod(sweepCount, revisitFactor) || revisitFactor == -1
                            continue
                        end
                        sampleTimestamp = datetime('now');

                        if bandIdx == 0
                            % A atualização das coordenadas geográficas do
                            % ponto de monitoração não precisa ser feita para
                            % a tarefa "Drive-test (Level+Azimuth)" porque essa
                            % tarefa já possui, no seu datagrama, a informação
                            % das coordenadas.

                            if ~receiverDriver.IsLevelAzimuth
                                acquireGpsData(obj, taskIdx, receiverHandle, gpsHandle, sampleTimestamp);
                            end

                        else
                            obj.Tasks(taskIdx) = class.RFlookBinLib.CheckFile(obj.Tasks(taskIdx), bandIdx, obj.App.General.fileFolder.userPath);

                            try
                                % ANTENNA SWITCH (IF APPLICABLE)
                                switchAntenna(obj, taskIdx, bandIdx)

                                % RECEIVER RECONFIGURATION (IF APPLICABLE)
                                if numActiveTasks > 1 || numBands > 1 || forceConfiguration
                                    if configMode
                                        setOperationMode(receiverDriver)
                                        configMode = false;
                                    end

                                    configureBand(receiverDriver, obj.Tasks(taskIdx).Bands(bandIdx).ScpiCommands)
                                    forceConfiguration = false;
                                end

                                % Bloco try/catch protege eventual erro, o que não causará dano à
                                % monitoração em si por se tratar de informação não essencial.
                                attenuationFactor = -1;
                                try
                                    attenuationFactor = queryAttenuation(receiverDriver);
                                catch
                                end

                                % maskTriggered: registra se foi evidenciado rompimento da máscara espectral.
                                maskTriggered = 0;

                                if isempty(obj.Tasks(taskIdx).Bands(bandIdx).Mask)
                                    % SINGLE TRACE
                                    traceData = acquireSpectrumTrace(obj, taskIdx, bandIdx, receiverHandle, udpPortHandle, sampleTimestamp);
                                    obj.Tasks(taskIdx).Bands(bandIdx).NumSweeps = obj.Tasks(taskIdx).Bands(bandIdx).NumSweeps+1;

                                else
                                    % BURST OF TRACES
                                    burstSweeps = obj.Tasks(taskIdx).Bands(bandIdx).Mask.Configuration.sweepsPerValidation;
                                    traceData   = zeros(burstSweeps, obj.Tasks(taskIdx).Bands(bandIdx).DataPoints, 'single');

                                    for sweepIdx = 1:burstSweeps
                                        traceData(sweepIdx,:) = acquireSpectrumTrace(obj, taskIdx, bandIdx, receiverHandle, udpPortHandle, sampleTimestamp);
                                        obj.Tasks(taskIdx).Bands(bandIdx).NumSweeps = obj.Tasks(taskIdx).Bands(bandIdx).NumSweeps+1;
                                    end

                                    averagedTrace = mean(traceData, 1);

                                    % METADATA UPDATE
                                    obj.Tasks(taskIdx).Bands(bandIdx).Mask.ValidationCount = obj.Tasks(taskIdx).Bands(bandIdx).Mask.ValidationCount + 1;

                                    % MASK BROKEN ANALISYS
                                    maskExceedance = (averagedTrace - obj.Tasks(taskIdx).Bands(bandIdx).Mask.Array) > 0;
                                    if any(maskExceedance)
                                        obj.Tasks(taskIdx).Bands(bandIdx).Mask.ViolationsPerBin = obj.Tasks(taskIdx).Bands(bandIdx).Mask.ViolationsPerBin + maskExceedance;

                                        peaksTable = util.TaskAnalysis.findMaskPeaks(obj.Tasks(taskIdx), bandIdx, averagedTrace, maskExceedance);
                                        if ~isempty(peaksTable)
                                            obj.Tasks(taskIdx).Bands(bandIdx).Mask.ViolationCount  = obj.Tasks(taskIdx).Bands(bandIdx).Mask.ViolationCount + 1;
                                            obj.Tasks(taskIdx).Bands(bandIdx).Mask.ExceedingPeaks  = peaksTable;
                                            obj.Tasks(taskIdx).Bands(bandIdx).Mask.LastViolationAt = sampleTimestamp;

                                            if isRegularTask
                                                maskEvent = struct( ...
                                                    'violationCount',  obj.Tasks(taskIdx).Bands(bandIdx).Mask.ViolationCount, ...
                                                    'exceedingPeaks',  peaksTable, ...
                                                    'lastViolationAt', sampleTimestamp ...
                                                );
                                                writematrix(jsonencode(maskEvent), ...
                                                    replace(obj.Tasks(taskIdx).Bands(bandIdx).OutputFile.CurrentFile.FullPath, {'~', '.bin'}, {'', '.txt'}), 'QuoteStrings', 'none', 'WriteMode', 'append', 'Encoding', 'UTF-8')
                                            end

                                            maskTriggered = 1;
                                        end
                                    end

                                    traceData = traceData(end,:);
                                end

                                obj.Tasks(taskIdx).RetryPolicy.receiver = struct( ...
                                    'failureCount', 0, ...
                                    'firstFailureAt', NaT, ...
                                    'lastFailureAt', NaT, ...
                                    'etherDLLFailureSince', NaT, ...
                                    'etherDLLRestarted', false ...
                                );

                                % WATERFALL MATRIX
                                waterfallIdx = mod(obj.Tasks(taskIdx).Bands(bandIdx).Waterfall.idx, obj.Tasks(taskIdx).Bands(bandIdx).Waterfall.Depth) + 1;

                                obj.Tasks(taskIdx).Bands(bandIdx).Waterfall.idx = waterfallIdx;
                                obj.Tasks(taskIdx).Bands(bandIdx).Waterfall.Matrix(waterfallIdx,:) = traceData(:,:,1);

                                [~, ~, numDims] = size(traceData);
                                if numDims > 1
                                    obj.Tasks(taskIdx).Bands(bandIdx).AzimuthTrace = traceData(:,:,2);
                                end

                                % ESTIMATED REVISIT TIME
                                if isempty(obj.Tasks(taskIdx).Bands(bandIdx).LastTimestamp)
                                    obj.Tasks(taskIdx).Bands(bandIdx).RevisitTime = obj.RevisitInfo.GlobalRevisitTime * revisitFactor;
                                else
                                    obj.Tasks(taskIdx).Bands(bandIdx).RevisitTime = ((obj.App.General.context.TASK_VIEW.integration.sampleTimeSeconds-1)*obj.Tasks(taskIdx).Bands(bandIdx).RevisitTime + seconds(sampleTimestamp-obj.Tasks(taskIdx).Bands(bandIdx).LastTimestamp))/obj.App.General.context.TASK_VIEW.integration.sampleTimeSeconds;
                                end
                                obj.Tasks(taskIdx).Bands(bandIdx).LastTimestamp = sampleTimestamp;

                                % FILE
                                if isRegularTask && (isempty(obj.Tasks(taskIdx).Bands(bandIdx).Mask) || ismember(obj.Tasks(taskIdx).TaskSpec.Script.Band(bandIdx).MaskTrigger.Status, [0, 3]) || ((obj.Tasks(taskIdx).TaskSpec.Script.Band(bandIdx).MaskTrigger.Status == 2) && maskTriggered))
                                    class.RFlookBinLib.EditFile(obj.Tasks(taskIdx), bandIdx, traceData, attenuationFactor, sampleTimestamp)
                                    obj.Tasks(taskIdx).Bands(bandIdx).OutputFile.WritedSamples = obj.Tasks(taskIdx).Bands(bandIdx).OutputFile.WritedSamples + 1;
                                end

                                % PLOT, WRITEDSAMPLES & MASKINFO (IF APPLICABLE)
                                notify(obj, 'BandDataAcquired', model.TaskEventData(taskIdx, bandIdx, maskTriggered))

                            catch ME
                                if strcmp(ME.identifier, 'TaskController:AcquisitionCancelled') || ...
                                        strcmp(obj.Tasks(taskIdx).Status, 'Cancelamento solicitado')
                                    % A solicitação de parada não é falha do receptor:
                                    % não registrar erro nem tentar reconectar.
                                    break
                                end

                                % O controle de erro do GPS se dá na função "acquireGpsData".
                                %
                                % O controle de erro do RECEPTOR se dá aqui, neste trecho do
                                % método "runLoop".
                                %
                                % O app tentará reativar a conexão toda vez que o contador de
                                % erro atingir um múltiplo de "class.Constants.errorCountTrigger".
                                % E, além disso, caso ultrapassado o tempo (em segundos) definido
                                % em "class.Constants.errorTimeTrigger", o app trocará o estado da
                                % tarefa de "Em andamento" → "Erro".

                                if ME.message == "If you specify a message identifier argument, you must specify the message text argument."
                                    pause(1)
                                end

                                obj.Tasks(taskIdx).LogEntries(end+1) = struct('level', 'error (RECEIVER)', 'timestamp', char(sampleTimestamp), 'message', ME.message);
                                recordFailure(obj, 'receiver', taskIdx, sampleTimestamp)

                                receiverDefinition = obj.Tasks(taskIdx).TaskSpec.Receiver.Config;
                                isTSMW = isfield(receiverDefinition, 'tag') && strcmpi(receiverDefinition.tag, 'TSMW');
                                isTSMWTraceTimeout = isTSMW && strcmp(ME.identifier, 'ReceiverLib:TraceAcquisitionTimeout');

                                if isTSMWTraceTimeout
                                    if isnat(obj.Tasks(taskIdx).RetryPolicy.receiver.etherDLLFailureSince)
                                        obj.Tasks(taskIdx).RetryPolicy.receiver.etherDLLFailureSince = sampleTimestamp;
                                    end
                                elseif isTSMW
                                    % Um erro diferente do timeout de aquisição interrompe a
                                    % continuidade da falha de comunicação do EtherDLL.
                                    obj.Tasks(taskIdx).RetryPolicy.receiver.etherDLLFailureSince = NaT;
                                    obj.Tasks(taskIdx).RetryPolicy.receiver.etherDLLRestarted = false;
                                end

                                notify(obj, 'ErrorRaised', model.TaskEventData(taskIdx, [], 'Receiver'))

                                msgError = '';
                                if isTSMWTraceTimeout
                                    receiverPolicy = obj.Tasks(taskIdx).RetryPolicy.receiver;
                                    failureDuration = seconds(datetime('now') - receiverPolicy.etherDLLFailureSince);

                                    % Suspende novas solicitações enquanto o EtherDLL pode estar
                                    % bloqueado na chamada DLL; reiniciar/reconectar somente após
                                    % a janela contínua de falha.
                                    while failureDuration < class.Constants.errorTimeTrigger
                                        if strcmp(obj.Tasks(taskIdx).Status, 'Cancelamento solicitado')
                                            break
                                        end
                                        pause(min(0.1, class.Constants.errorTimeTrigger - failureDuration))
                                        failureDuration = seconds(datetime('now') - receiverPolicy.etherDLLFailureSince);
                                    end

                                    if strcmp(obj.Tasks(taskIdx).Status, 'Cancelamento solicitado')
                                        break
                                    end

                                    if failureDuration >= class.Constants.errorTimeTrigger
                                        if receiverPolicy.etherDLLRestarted
                                            updateTaskStatus(obj, taskIdx, 'error');
                                            break
                                        end

                                        try
                                            receiverConfig = obj.Tasks(taskIdx).Connections.receiver.UserData.Config;
                                            isLocalEtherDLL = obj.App.receiverObj.isLocalEtherDLL(receiverConfig);

                                            if isLocalEtherDLL
                                                recoveryMessage = ['EtherDLL local não reiniciado; ' ...
                                                    'tentando reconectar.'];
                                            else
                                                recoveryMessage = ['EtherDLL remoto não reiniciado localmente; ' ...
                                                    'tentando reconectar.'];
                                            end

                                            obj.Tasks(taskIdx).RetryPolicy.receiver.etherDLLRestarted = true;
                                            obj.Tasks(taskIdx).RetryPolicy.receiver.etherDLLFailureSince = datetime('now');
                                            obj.Tasks(taskIdx).LogEntries(end+1) = struct( ...
                                                'level', 'warning (ETHERDLL)', ...
                                                'timestamp', char(datetime('now')), ...
                                                'message', recoveryMessage ...
                                            );

                                            [msgError, reconnectedHandle] = reconnectAttempt(obj.App.receiverObj, ...
                                                obj.Tasks(taskIdx).Connections.receiver.UserData.Config, ...
                                                obj.Tasks(taskIdx).TaskSpec.Receiver.Config, ...
                                                obj.Tasks(taskIdx).Bands(bandIdx).ScpiCommands ...
                                            );

                                            if isempty(msgError) && ~isempty(reconnectedHandle)
                                                receiverHandle = reconnectedHandle;
                                                receiverHandle.UserData.SyncMode = obj.Tasks(taskIdx).TaskSpec.Receiver.Sync;
                                                obj.Tasks(taskIdx).Connections.receiver = receiverHandle;
                                                obj.Tasks(taskIdx).TaskSpec.Receiver.Handle = receiverHandle;
                                                receiverDriver = model.ReceiverDriver.create( ...
                                                    obj.Tasks(taskIdx).TaskSpec.Receiver.Config, receiverHandle);
                                            end

                                            if ~isempty(msgError)
                                                if isLocalEtherDLL
                                                    reconnectMessage = sprintf( ...
                                                        'EtherDLL local não reiniciado; a reconexão falhou: %s', msgError);
                                                else
                                                    reconnectMessage = sprintf( ...
                                                        'A reconexão ao EtherDLL remoto falhou: %s', msgError);
                                                end
                                                obj.Tasks(taskIdx).LogEntries(end+1) = struct( ...
                                                    'level', 'warning (ETHERDLL)', ...
                                                    'timestamp', char(datetime('now')), ...
                                                    'message', reconnectMessage ...
                                                );
                                                updateTaskStatus(obj, taskIdx, 'error');
                                                break
                                            end

                                        catch restartError
                                            obj.Tasks(taskIdx).LogEntries(end+1) = struct( ...
                                                'level', 'error (ETHERDLL)', ...
                                                'timestamp', char(datetime('now')), ...
                                                'message', restartError.message ...
                                            );
                                            updateTaskStatus(obj, taskIdx, 'error');
                                            break
                                        end
                                    end

                                    % Se a reconexão foi recuperada, tenta as demais bandas
                                    % neste ciclo; uma banda com resposta atrasada não deve
                                    % bloquear a atualização das outras.
                                    if isempty(msgError)
                                        continue
                                    else
                                        break
                                    end
                                else
                                    [msgError, reconnectedHandle] = reconnectAttempt(obj.App.receiverObj, ...
                                        obj.Tasks(taskIdx).Connections.receiver.UserData.Config, ...
                                        obj.Tasks(taskIdx).TaskSpec.Receiver.Config, ...
                                        obj.Tasks(taskIdx).Bands(bandIdx).ScpiCommands ...
                                    );

                                    if isempty(msgError) && ~isempty(reconnectedHandle)
                                        receiverHandle = reconnectedHandle;
                                        receiverHandle.UserData.SyncMode = obj.Tasks(taskIdx).TaskSpec.Receiver.Sync;
                                        obj.Tasks(taskIdx).Connections.receiver = receiverHandle;
                                        obj.Tasks(taskIdx).TaskSpec.Receiver.Handle = receiverHandle;
                                        receiverDriver = model.ReceiverDriver.create( ...
                                            obj.Tasks(taskIdx).TaskSpec.Receiver.Config, receiverHandle);
                                    elseif ~isempty(msgError)
                                        updateTaskStatus(obj, taskIdx, 'error');
                                        break
                                    end
                                end
                            end
                        end
                    end
                end

                sweepCount = sweepCount+1;
                pause(max(obj.RevisitInfo.GlobalRevisitTime-toc(sweepStartTic), .001))
            end

            disconnectIdleTaskReceivers(obj)
            start(obj.App.TaskSchedulerTimer)

            obj.RevisitInfo = [];
            notify(obj, 'RevisitInfoChanged')
        end
    end


    methods (Access = {?winAppColeta, ?winAppColeta_exported})
        %-----------------------------------------------------------------%
        function value = hasPendingTaskStart(obj)
            value = isfinite(obj.PendingStartTaskIdx) || isfinite(obj.PreconnectedStartTaskIdx);
        end

        %-----------------------------------------------------------------%
        function wasCancelled = cancelPendingTaskStart(obj, taskIdx, disconnectReceiver)
            if nargin < 2
                taskIdx = [];
            end
            if nargin < 3
                disconnectReceiver = false;
            end

            activeTaskIdx = obj.PendingStartTaskIdx;
            if ~isfinite(activeTaskIdx)
                activeTaskIdx = obj.PreconnectedStartTaskIdx;
            end

            wasCancelled = isfinite(activeTaskIdx) && ...
                (isempty(taskIdx) || activeTaskIdx == taskIdx);
            if ~wasCancelled
                return
            end

            receiverConfig = [];
            if activeTaskIdx <= numel(obj.Tasks)
                try
                    receiverConfig = buildReceiverConfig(obj.Tasks(activeTaskIdx));
                catch
                end
            end

            obj.PendingStartAttemptId = obj.PendingStartAttemptId + 1;
            cancelFcn = obj.PendingStartCancelFcn;
            clearPendingStartWatchdog(obj)
            obj.PendingStartCancelFcn = [];
            obj.PendingStartTaskIdx = NaN;
            obj.PendingStartAttemptCount = 0;
            if obj.PreconnectedStartTaskIdx == activeTaskIdx
                obj.PreconnectedStartTaskIdx = NaN;
                obj.PreconnectedStartHandle = [];
            end

            if isa(cancelFcn, 'function_handle')
                try
                    cancelFcn()
                catch
                end
            end

            if disconnectReceiver && ~isempty(receiverConfig)
                disconnectTaskReceiver(obj, activeTaskIdx, receiverConfig)
            end
        end

        %-----------------------------------------------------------------%
        function shutdown(obj)
            cancelPendingTaskStart(obj)

            if isempty(obj.App) || ~isvalid(obj.App)
                return
            end

            schedulerTimer = obj.App.TaskSchedulerTimer;
            try
                if isvalid(schedulerTimer)
                    stop(schedulerTimer)
                    delete(schedulerTimer)
                end
            catch
            end

            if ~isempty(obj.App.receiverObj)
                disconnectAll(obj.App.receiverObj)
            end
        end

        %-----------------------------------------------------------------%
        function hasChanged = updateTaskStatus(obj, taskIdx, evtName)
            arguments
                obj
                taskIdx
                evtName {mustBeMember(evtName, {'routineCheck', 'error', 'cancellationRequested'})}
            end

            % Função responsável por trocar o estado das tarefas, de "Na
            % fila" para "Em andamento", "Em andamento" para "Erro" etc.
            %
            % Lembrando que o estado de uma nova tarefa é "Na fila", exceto
            % quando ocorre algum erro no processo de criação (decorrente
            % de uma configuração de um parâmetro não aceito pelo receptor,
            % por exemplo). Nesse caso, o estado será "Erro".
            %
            % Caso não exista alguma tarefa em execução, o obj.IsRunning
            % será igual a "false", e o timer do app estará ativo, o que o
            % fará avaliar a cada minuto o estado de todas as tarefas, nesta
            % função, de forma que:
            % (a) Seja iniciada uma tarefa no estado "Na fila";
            % (b) Seja realizada uma nova tentativa de iniciar uma tarefa
            %     no estado "Erro" (o que ocorrerá a cada 15 minutos).

            timestamp = datetime('now');

            hasChanged    = false;
            initialStatus = obj.Tasks(taskIdx).Status;

            % Não iniciar outra tarefa enquanto uma conexão TSMW remota aguarda
            % a resposta assíncrona de identificação.
            if isfinite(obj.PendingStartTaskIdx) && ...
                    (taskIdx == obj.PendingStartTaskIdx || ismember(initialStatus, {'Na fila', 'Erro'}))
                return
            end
            if isfinite(obj.PreconnectedStartTaskIdx) && ...
                    taskIdx ~= obj.PreconnectedStartTaskIdx && ismember(initialStatus, {'Na fila', 'Erro'})
                return
            end

            switch obj.Tasks(taskIdx).Status
                case 'Em andamento'
                    % Verifica se a tarefa deve ser finalizada, seja 
                    % por ter atingido o tempo de término ou por ter 
                    % recebido um evento de erro ou cancelamento.
                    if obj.Tasks(taskIdx).Timing.endedAt < timestamp || ismember(evtName, {'error', 'cancellationRequested'})
                        hasChanged = true;

                        if obj.Tasks(taskIdx).Timing.endedAt < timestamp
                            obj.Tasks(taskIdx).Status = 'Concluída';
                        else
                            switch evtName
                                case 'error'
                                    obj.Tasks(taskIdx).Status = 'Erro';
                                case 'cancellationRequested'
                                    obj.Tasks(taskIdx).Status = 'Cancelamento solicitado';
                            end
                        end

                        obj.Tasks(taskIdx).LogEntries(end+1) = struct( ...
                            'level', 'task', ...
                            'timestamp', char(timestamp), ...
                            'message', sprintf('Alterado o estado da tarefa: Em andamento → %s.', obj.Tasks(taskIdx).Status) ...
                        );

                        for bandIdx = 1:numel(obj.Tasks(taskIdx).Bands)
                            obj.Tasks(taskIdx) = class.RFlookBinLib.CloseFile(obj.Tasks(taskIdx), bandIdx);
                            obj.Tasks(taskIdx).Bands(bandIdx).IsActive = false;
                        end

                    else
                        if strcmp(obj.Tasks(taskIdx).TaskSpec.Script.Observation.Type, 'Samples')
                            bandCompletionFlags = [];
                            for bandIdx = 1:numel(obj.Tasks(taskIdx).Bands)
                                if obj.Tasks(taskIdx).Bands(bandIdx).IsActive
                                    if obj.Tasks(taskIdx).Bands(bandIdx).NumSweeps == obj.Tasks(taskIdx).TaskSpec.Script.Band(bandIdx).instrObservationSamples
                                        obj.Tasks(taskIdx) = class.RFlookBinLib.CloseFile(obj.Tasks(taskIdx), bandIdx);
                                        obj.Tasks(taskIdx).Bands(bandIdx).IsActive = false;
                                        bandCompletionFlags(end+1) = true;

                                    else
                                        bandCompletionFlags(end+1) = false;
                                    end
                                end
                            end

                            if all(bandCompletionFlags)
                                hasChanged = true;

                                obj.Tasks(taskIdx).Status = 'Concluída';
                                obj.Tasks(taskIdx).Timing.endedAt = timestamp;
                                obj.Tasks(taskIdx).LogEntries(end+1) = struct( ...
                                    'level', 'task', ...
                                    'timestamp', char(timestamp), ...
                                    'message', sprintf('Alterado o estado da tarefa: Em andamento → %s.', obj.Tasks(taskIdx).Status) ...
                                );

                            elseif any(bandCompletionFlags)
                                hasChanged = true;
                            end
                        end
                    end

                case {'Na fila', 'Erro'}
                    if strcmp(obj.Tasks(taskIdx).Status, 'Erro')
                        if isnat(obj.Tasks(taskIdx).Timing.startupAt)
                            obj.Tasks(taskIdx).Timing.startupAt = timestamp;
                        end

                        startupTimestamp = obj.Tasks(taskIdx).Timing.startupAt;
                        if isequal(dateshift(timestamp, 'start', 'minute'), dateshift(startupTimestamp, 'start', 'minute'))
                            return
                        end

                        % Registra esta tentativa antes de chamar startTask. Se a
                        % inicialização falhar e reativar o timer, o callback
                        % reentrante não repetirá a tentativa no mesmo minuto.
                        obj.Tasks(taskIdx).Timing.startupAt = timestamp;
                    end

                    if obj.Tasks(taskIdx).Timing.startedAt < timestamp
                        switch obj.Tasks(taskIdx).TaskSpec.Script.Observation.Type
                            case {'Duration', 'Time'}
                                if isnat(obj.Tasks(taskIdx).Timing.endedAt) || (obj.Tasks(taskIdx).Timing.endedAt > timestamp)
                                    hasChanged = true;
                                end

                            case 'Samples'
                                hasChanged = true;
                        end
                    end

                    if hasChanged
                        receiverConfig = buildReceiverConfig(obj.Tasks(taskIdx));
                        isRemoteTSMW = isfield(receiverConfig, 'Tag') && ...
                            strcmpi(receiverConfig.Tag, 'TSMW') && ...
                            ~obj.App.receiverObj.isLocalEtherDLL(receiverConfig);

                        isPreconnectedStart = isfinite(obj.PreconnectedStartTaskIdx) && ...
                            obj.PreconnectedStartTaskIdx == taskIdx;

                        if isRemoteTSMW && ~isPreconnectedStart
                            obj.PendingStartAttemptCount = 0;
                            startAsyncTaskConnection(obj, taskIdx)

                            hasChanged = false;
                            return
                        end

                        try
                            if strcmp(obj.App.TaskSchedulerTimer.Running, 'on')
                                stop(obj.App.TaskSchedulerTimer)
                            end
                            if isPreconnectedStart
                                startTask(obj, taskIdx, obj.PreconnectedStartHandle)
                                obj.PreconnectedStartTaskIdx = NaN;
                                obj.PreconnectedStartHandle = [];
                            else
                                startTask(obj, taskIdx);
                            end

                            obj.Tasks(taskIdx).Status = 'Em andamento';
                            obj.Tasks(taskIdx).Connections.receiver.UserData.SyncMode = obj.Tasks(taskIdx).TaskSpec.Receiver.Sync;
                            obj.Tasks(taskIdx).LogEntries(end+1) = struct('level', 'task', 'timestamp', char(timestamp), 'message', 'Iniciada a execução da tarefa.');

                        catch ME
                            if isfinite(obj.PreconnectedStartTaskIdx) && obj.PreconnectedStartTaskIdx == taskIdx
                                obj.PreconnectedStartTaskIdx = NaN;
                                obj.PreconnectedStartHandle = [];
                            end
                            obj.Tasks(taskIdx).Status = 'Erro';
                            obj.Tasks(taskIdx).LogEntries(end+1) = struct('level', 'error', 'timestamp', char(timestamp), 'message', getReport(ME));
                            receiverConfig = buildReceiverConfig(obj.Tasks(taskIdx));
                            if isfield(receiverConfig, 'Tag') && strcmpi(receiverConfig.Tag, 'TSMW') && ...
                                    ~obj.App.receiverObj.isLocalEtherDLL(receiverConfig)
                                disconnectTaskReceiver(obj, taskIdx, receiverConfig)
                            end
                            hasChanged = false;

                            if strcmp(obj.App.TaskSchedulerTimer.Running, 'off') && ~obj.IsRunning
                                start(obj.App.TaskSchedulerTimer)
                            end
                        end
                    end
            end

            if hasChanged
                notify(obj, 'StatusChanged', model.TaskEventData(taskIdx))
            end

            if ~strcmp(initialStatus, obj.Tasks(taskIdx).Status)
                notify(obj, 'TasksChanged')
            end
        end

        %-----------------------------------------------------------------%
        function resetTaskBands(obj, idx, resetSweepCount)
            for bandIdx = 1:numel(obj.Tasks(idx).Bands)
                obj.Tasks(idx).Bands(bandIdx).SyncModeRef = '';
                obj.Tasks(idx).Bands(bandIdx).LastTimestamp = [];
                obj.Tasks(idx).Bands(bandIdx).IsActive = true;

                if resetSweepCount
                    obj.Tasks(idx).Bands(bandIdx).NumSweeps = 0;
                end
            end
        end

        %-----------------------------------------------------------------%
        function task = resolveStreamingHandle(obj, task)
            % Usada tanto no início de uma tarefa quanto na reconexão de
            % tarefas persistidas.

            if model.ReceiverDriver(task.TaskSpec.Receiver.Config).IsStreaming
                [obj.UDPPortArray, udpPortIdx] = util.SocketPorts.findOrCreateUdpPort(obj.UDPPortArray, obj.App.EB500Obj.udpPort);
                if ~isempty(udpPortIdx)
                    task.TaskSpec.Streaming.Handle = obj.UDPPortArray{udpPortIdx};
                    task.Connections.stream = task.TaskSpec.Streaming.Handle;
                end
            end
        end

        %-----------------------------------------------------------------%
        function [task, msgError] = resolveGpsHandle(obj, task)
            % Usada tanto no início de uma tarefa quanto na reconexão de
            % tarefas persistidas.

            msgError = '';

            if ~isempty(task.TaskSpec.GPS.Selection)
                instrSelected = struct( ...
                    'Type', task.TaskSpec.GPS.Selection.Type{1}, ...
                    'Parameters', jsondecode(task.TaskSpec.GPS.Selection.Parameters{1}) ...
                );

                [gpsIdx, msgError] = connect(obj.App.gpsObj, instrSelected);
                if isempty(msgError)
                    task.TaskSpec.GPS.Handle = obj.App.gpsObj.Table.Handle{gpsIdx};
                    task.GPS                 = task.TaskSpec.GPS.Handle;
                end
            end
        end
    end


    methods (Access = private)
        %-----------------------------------------------------------------%
        function startAsyncTaskConnection(obj, taskIdx)
            if taskIdx > numel(obj.Tasks) || isempty(obj.App) || ~isvalid(obj.App)
                return
            end

            obj.PendingStartTaskIdx = taskIdx;
            obj.PendingStartAttemptCount = obj.PendingStartAttemptCount + 1;
            obj.PendingStartAttemptId = obj.PendingStartAttemptId + 1;
            attemptId = obj.PendingStartAttemptId;
            receiverConfig = buildReceiverConfig(obj.Tasks(taskIdx));

            if obj.PendingStartAttemptCount == 1
                obj.Tasks(taskIdx).LogEntries(end+1) = struct( ...
                    'level', 'task', ...
                    'timestamp', char(datetime('now')), ...
                    'message', 'Conectando ao EtherDLL remoto; aguardando identificação do TSMW.' ...
                );
                notify(obj, 'StatusChanged', model.TaskEventData(taskIdx))
                notify(obj, 'TasksChanged')
            else
                obj.Tasks(taskIdx).LogEntries(end+1) = struct( ...
                    'level', 'task', ...
                    'timestamp', char(datetime('now')), ...
                    'message', sprintf('Nova tentativa de identificação do TSMW remoto (%d/3).', obj.PendingStartAttemptCount) ...
                );
                notify(obj, 'TasksChanged')
            end

            try
                cancelFcn = connectAsync(obj.App.receiverObj, receiverConfig, ...
                    @(receiverIdx, connectionError, receiverHandle) completeAsyncTaskStart( ...
                        obj, taskIdx, attemptId, receiverIdx, connectionError, receiverHandle));
            catch ME
                completeAsyncTaskStart(obj, taskIdx, attemptId, [], ME, []);
                return
            end

            if ~isfinite(obj.PendingStartTaskIdx) || obj.PendingStartTaskIdx ~= taskIdx || ...
                    obj.PendingStartAttemptId ~= attemptId
                return
            end

            obj.PendingStartCancelFcn = cancelFcn;
            watchdogSeconds = max(5, 6 * class.Constants.idnTimeout);
            obj.PendingStartWatchdog = timer( ...
                'ExecutionMode', 'singleShot', ...
                'StartDelay', watchdogSeconds, ...
                'TimerFcn', @(~,~)handlePendingStartTimeout(obj, taskIdx, attemptId));
            start(obj.PendingStartWatchdog)
        end

        %-----------------------------------------------------------------%
        function completeAsyncTaskStart(obj, taskIdx, attemptId, receiverIdx, connectionError, receiverHandle)
            if ~isfinite(obj.PendingStartTaskIdx) || obj.PendingStartTaskIdx ~= taskIdx || ...
                    obj.PendingStartAttemptId ~= attemptId
                return
            end

            clearPendingStartWatchdog(obj)
            obj.PendingStartCancelFcn = [];

            if isempty(obj.App) || ~isvalid(obj.App) || taskIdx > numel(obj.Tasks)
                obj.PendingStartTaskIdx = NaN;
                obj.PendingStartAttemptCount = 0;
                return
            end

            timestamp = datetime('now');
            if ~isempty(connectionError)
                retryPendingTaskStart(obj, taskIdx, getReport(connectionError));
            elseif isempty(receiverIdx) || isempty(receiverHandle) || ~isvalid(receiverHandle)
                retryPendingTaskStart(obj, taskIdx, ...
                    'A conexão assíncrona ao TSMW terminou sem disponibilizar um socket válido.');
            else
                obj.PendingStartTaskIdx = NaN;
                obj.PendingStartAttemptCount = 0;
                obj.Tasks(taskIdx).Connections.receiver = receiverHandle;
                obj.Tasks(taskIdx).TaskSpec.Receiver.Handle = receiverHandle;
                obj.PreconnectedStartTaskIdx = taskIdx;
                obj.PreconnectedStartHandle = receiverHandle;
                obj.Tasks(taskIdx).LogEntries(end+1) = struct( ...
                    'level', 'task', ...
                    'timestamp', char(timestamp), ...
                    'message', 'Identificação do TSMW remoto concluída; iniciando a tarefa.' ...
                );

                notify(obj, 'StatusChanged', model.TaskEventData(taskIdx))
                notify(obj, 'TasksChanged')

                scheduleTaskCheck(obj)
            end
        end

        %-----------------------------------------------------------------%
        function handlePendingStartTimeout(obj, taskIdx, attemptId)
            if ~isfinite(obj.PendingStartTaskIdx) || obj.PendingStartTaskIdx ~= taskIdx || ...
                    obj.PendingStartAttemptId ~= attemptId
                return
            end

            cancelFcn = obj.PendingStartCancelFcn;
            obj.PendingStartCancelFcn = [];
            obj.PendingStartAttemptId = obj.PendingStartAttemptId + 1;
            clearPendingStartWatchdog(obj)
            if isa(cancelFcn, 'function_handle')
                try
                    cancelFcn()
                catch
                end
            end

            retryPendingTaskStart(obj, taskIdx, ...
                sprintf('A tentativa de identificação excedeu %.1f s; o socket foi cancelado.', ...
                max(5, 6 * class.Constants.idnTimeout)));
        end

        %-----------------------------------------------------------------%
        function retryPendingTaskStart(obj, taskIdx, failureMessage)
            if taskIdx > numel(obj.Tasks)
                obj.PendingStartTaskIdx = NaN;
                obj.PendingStartAttemptCount = 0;
                return
            end

            receiverConfig = buildReceiverConfig(obj.Tasks(taskIdx));
            disconnectTaskReceiver(obj, taskIdx, receiverConfig)

            if obj.PendingStartAttemptCount < 3
                obj.Tasks(taskIdx).LogEntries(end+1) = struct( ...
                    'level', 'warning', ...
                    'timestamp', char(datetime('now')), ...
                    'message', sprintf('Falha na tentativa %d/3 de conexão ao TSMW remoto: %s', ...
                    obj.PendingStartAttemptCount, failureMessage) ...
                );
                notify(obj, 'TasksChanged')
                startAsyncTaskConnection(obj, taskIdx)
                return
            end

            obj.PendingStartTaskIdx = NaN;
            obj.PendingStartAttemptCount = 0;
            obj.Tasks(taskIdx).Status = 'Erro';
            obj.Tasks(taskIdx).LogEntries(end+1) = struct( ...
                'level', 'error', ...
                'timestamp', char(datetime('now')), ...
                'message', sprintf('Falha após três tentativas de conexão ao TSMW remoto. Instrumento desconectado. %s', failureMessage) ...
            );
            notify(obj, 'StatusChanged', model.TaskEventData(taskIdx))
            notify(obj, 'TasksChanged')
            scheduleTaskCheck(obj)
        end

        %-----------------------------------------------------------------%
        function disconnectTaskReceiver(obj, taskIdx, receiverConfig)
            protectedHandles = {};
            for ii = 1:numel(obj.Tasks)
                if ii == taskIdx || ~ismember(obj.Tasks(ii).Status, ...
                        {'Na fila', 'Em andamento', 'Cancelamento solicitado'})
                    continue
                end
                receiverHandle = obj.Tasks(ii).Connections.receiver;
                if ~isempty(receiverHandle)
                    protectedHandles{end+1} = receiverHandle; %#ok<AGROW>
                end
                receiverHandle = obj.Tasks(ii).TaskSpec.Receiver.Handle;
                if ~isempty(receiverHandle)
                    protectedHandles{end+1} = receiverHandle; %#ok<AGROW>
                end
            end

            disconnectByConfig(obj.App.receiverObj, receiverConfig, protectedHandles)
        end

        %-----------------------------------------------------------------%
        function disconnectIdleTaskReceivers(obj)
            terminalStatuses = {'Concluída', 'Cancelada', 'Erro'};

            for taskIdx = 1:numel(obj.Tasks)
                if ~ismember(obj.Tasks(taskIdx).Status, terminalStatuses)
                    continue
                end

                receiverConfig = buildReceiverConfig(obj.Tasks(taskIdx));
                if ~isfield(receiverConfig, 'Tag') || ~strcmpi(receiverConfig.Tag, 'TSMW')
                    continue
                end

                endpointKey = receiverEndpointKey(obj, receiverConfig);
                hasPendingUse = false;
                pendingTaskIdxs = [obj.PendingStartTaskIdx, obj.PreconnectedStartTaskIdx];
                pendingTaskIdxs = pendingTaskIdxs(isfinite(pendingTaskIdxs));
                for pendingIdx = pendingTaskIdxs
                    if pendingIdx <= numel(obj.Tasks) && ...
                            strcmp(endpointKey, receiverEndpointKey(obj, buildReceiverConfig(obj.Tasks(pendingIdx))))
                        hasPendingUse = true;
                        break
                    end
                end
                if hasPendingUse
                    continue
                end

                hasQueuedOrActiveUse = false;
                for otherIdx = 1:numel(obj.Tasks)
                    if otherIdx == taskIdx || ~ismember(obj.Tasks(otherIdx).Status, ...
                            {'Na fila', 'Em andamento', 'Cancelamento solicitado'})
                        continue
                    end

                    otherConfig = buildReceiverConfig(obj.Tasks(otherIdx));
                    if strcmp(endpointKey, receiverEndpointKey(obj, otherConfig))
                        hasQueuedOrActiveUse = true;
                        break
                    end
                end

                if ~hasQueuedOrActiveUse
                    disconnectTaskReceiver(obj, taskIdx, receiverConfig)
                end
            end
        end

        %-----------------------------------------------------------------%
        function endpointKey = receiverEndpointKey(~, receiverConfig)
            parameters = receiverConfig.Parameters;
            ip = '';
            port = '';
            if isfield(parameters, 'IP')
                ip = char(string(parameters.IP));
            end
            if strcmpi(ip, 'localhost')
                ip = '127.0.0.1';
            end
            if isfield(parameters, 'Port')
                port = char(string(parameters.Port));
            end
            endpointKey = lower(sprintf('%s:%s', ip, port));
        end

        %-----------------------------------------------------------------%
        function scheduleTaskCheck(obj)
            if obj.IsRunning || isempty(obj.App) || ~isvalid(obj.App)
                return
            end

            schedulerTimer = obj.App.TaskSchedulerTimer;
            if isempty(schedulerTimer) || ~isvalid(schedulerTimer)
                return
            end
            if strcmp(schedulerTimer.Running, 'on')
                stop(schedulerTimer)
            end
            schedulerTimer.StartDelay = 0.05;
            start(schedulerTimer)
        end

        %-----------------------------------------------------------------%
        function clearPendingStartWatchdog(obj)
            watchdog = obj.PendingStartWatchdog;
            obj.PendingStartWatchdog = [];
            try
                if ~isempty(watchdog) && isvalid(watchdog)
                    stop(watchdog)
                    delete(watchdog)
                end
            catch
            end
        end

        %-----------------------------------------------------------------%
        function startTask(obj, idx, receiverHandle)
            if nargin < 3
                receiverHandle = [];
            end
            hasPreconnectedHandle = ~isempty(receiverHandle);

            taskSpec = obj.Tasks(idx).TaskSpec;

            % Uma tarefa criada com o receptor indisponível, ou cuja configuração foi
            % recusada, não tem as bandas inicializadas.
            if isempty(obj.Tasks(idx).Bands)
                if isempty(receiverHandle)
                    [receiverIdx, msgError] = connect(obj.App.receiverObj, buildReceiverConfig(obj.Tasks(idx)));
                    if ~isempty(msgError)
                        error(msgError)
                    end
                    receiverHandle = obj.App.receiverObj.Table.Handle{receiverIdx};
                end

                msgError = reinitializeReceiver(obj.Tasks(idx), receiverHandle, obj.App.EMSatObj, obj.App.ERMxObj);
                if ~isempty(msgError)
                    error(msgError)
                end
            end

            % RECEIVER
            if ~hasPreconnectedHandle
                [msgError, receiverHandle] = reconnectAttempt(obj.App.receiverObj, ...
                    buildReceiverConfig(obj.Tasks(idx)), ...
                    obj.Tasks(idx).TaskSpec.Receiver.Config, ...
                    obj.Tasks(idx).Bands(1).ScpiCommands ...
                );

                if ~isempty(msgError)
                    error(msgError)
                end
            else
                receiverDriver = model.ReceiverDriver.create( ...
                    obj.Tasks(idx).TaskSpec.Receiver.Config, receiverHandle);
                restoreConfiguration(receiverDriver, obj.Tasks(idx).Bands(1).ScpiCommands)
            end

            if ~isempty(receiverHandle)
                obj.Tasks(idx).Connections.receiver = receiverHandle;
                obj.Tasks(idx).TaskSpec.Receiver.Handle = receiverHandle;
                receiverHandle.UserData.SyncMode = obj.Tasks(idx).TaskSpec.Receiver.Sync;
            end
            
            receiverHandle = obj.Tasks(idx).Connections.receiver;

            % STREAMING
            if isempty(obj.Tasks(idx).Connections.stream)
                if model.ReceiverDriver(taskSpec.Receiver.Config).IsStreaming
                    obj.Tasks(idx) = resolveStreamingHandle(obj, obj.Tasks(idx));
                end
            else
                if contains(obj.Tasks(idx).ReceiverId, 'EB500')                 && ...
                        ~contains(taskSpec.Type, 'Drive-test (Level+Azimuth)') &&...
                        isempty(obj.Tasks(idx).Bands(1).Datagrams)

                    udpPortHandle = obj.Tasks(idx).Connections.stream;
                    obj.Tasks(idx) = class.EB500Lib.DatagramRead_PSCAN_PreTask(obj.App.EB500Obj, obj.Tasks(idx), receiverHandle, udpPortHandle);
                end
            end

            % GPS
            if isempty(obj.Tasks(idx).Connections.gps)
                if ~isempty(taskSpec.GPS.Selection)
                    [obj.Tasks(idx), msgError] = resolveGpsHandle(obj, obj.Tasks(idx));
                    if ~isempty(msgError)
                        error(msgError)
                    end
                end
            end

            % ANTENNA TRACKING (EMSat)
            if strcmp(taskSpec.Antenna.Switch.Name, 'EMSat')
                util.AntennaTracking.verifyPointing(obj.App, 'mainApp', taskSpec.Antenna.MetaData, obj.App.progressDialog);
            end

            % MASK, FILE & WATERFALL MATRIX
            baseName = sprintf('appColeta_%s', datestr(now, 'yymmdd_THHMMSS'));
            for bandIdx = 1:numel(obj.Tasks(idx).Bands)
                bandId = taskSpec.Script.Band(bandIdx).ID;

                % ANTENNA SWITCH & ACU
                % Esse trecho do código consiste na tentativa de obter a posição
                % da antena, inserindo-a no arquivo binário e apresentando no
                % painel de metadados.
                %
                % Erros retornáveis:
                % - Caso não tenha sido desabilitado o Polling/Bus da ACU
                % no Compass.
                % - Caso a ACU não esteja acessível ('MCL-3' e 'MCC-1' ainda
                % não possuem); e 'MKA-1' ainda não é controlável por falta
                % de conectividade de rede (o app não "enxerga" a ACU).
                %
                % Os erros não travam a execução do código pois a antena
                % pode ter sido apontada manualmente ou automaticamente - este
                % último poderia ter sido conduzido no momento de criação da
                % tarefa (e posteriormente reabilitado o controle da ACU pelo
                % Compass.
                if strcmp(taskSpec.Antenna.Switch.Name, 'EMSat')
                    antennaName = extractBefore(taskSpec.Script.Band(bandIdx).instrAntenna, ' ');
                    [antennaPos, errorMsg] = obj.App.EMSatObj.AntennaPositionGET(antennaName);
                    obj.Tasks(idx).Bands(bandIdx).Antenna.Position = jsonencode(antennaPos);

                    if ~isempty(errorMsg)
                        obj.Tasks(idx).LogEntries(end+1) = struct('level', 'startup', 'timestamp', datestr(now), 'message', sprintf('ID: %.0f\n%s ACU - %s', bandId, antennaName, errorMsg));
                    end
                end

                % MASK
                obj.Tasks(idx).Bands(bandIdx).Mask = [];
                if contains(taskSpec.Type, 'Rompimento de Máscara Espectral') && taskSpec.Script.Band(bandIdx).MaskTrigger.Status
                    maskInfo  = util.SpectralMask.readMaskFile(taskSpec.MaskFile);
                    maskArray = util.SpectralMask.buildMaskArray(maskInfo, taskSpec.Script.Band(bandIdx));

                    maskConfiguration = taskSpec.Script.Band(bandIdx).MaskTrigger.Configuration;
                    if isempty(maskConfiguration)
                        maskConfiguration = class.Constants.defaultMaskConfiguration;
                    end

                    obj.Tasks(idx).Bands(bandIdx).Mask = struct('Table', maskInfo.Table, 'Array', maskArray, 'ValidationCount', 0, ...
                                                            'ViolationsPerBin', zeros(1, taskSpec.Script.Band(bandIdx).instrDataPoints), ...
                                                            'ViolationCount', 0, 'ExceedingPeaks', '', 'LastViolationAt', NaT, 'Configuration', maskConfiguration);
                    obj.Tasks(idx).LogEntries(end+1)    = struct('level', 'mask', 'timestamp', datestr(now), 'message', sprintf('ID %.0f\n%s', bandId, jsonencode(maskInfo.Table)));
                end

                % FILE
                obj.Tasks(idx).Bands(bandIdx).OutputFile = struct( ...
                    'Fileversion', class.Constants.fileVersion,     ...
                    'Basename', sprintf('%s_ID%.0f', baseName, bandId), ...
                    'Filecount', 0, ...
                    'WritedSamples', 0, ...
                    'CurrentFile', [] ...
                );

                [obj.Tasks(idx).Bands(bandIdx).OutputFile.Filecount, ...
                 obj.Tasks(idx).Bands(bandIdx).OutputFile.CurrentFile] = class.RFlookBinLib.OpenFile(obj.Tasks(idx), bandIdx, obj.App.General.fileFolder.userPath);

                logMsg = sprintf('ID: %.0f\nscpiSet_Config: "%s"\nscpiSet_Att: "%s"\nReceiverState: "%s"\nFilename (base): %s', ...
                    bandId, ...
                    obj.Tasks(idx).Bands(bandIdx).ScpiCommands.configSET, ...
                    obj.Tasks(idx).Bands(bandIdx).ScpiCommands.attSET, ...
                    obj.Tasks(idx).Bands(bandIdx).ReceiverState, ...
                    obj.Tasks(idx).Bands(bandIdx).OutputFile.Basename ...
                );
                obj.Tasks(idx).LogEntries(end+1) = struct('level', 'startup', 'timestamp', datestr(now), 'message', logMsg);

                % WATERFALL MATRIX
                dataPoints     = taskSpec.Script.Band(bandIdx).instrDataPoints;
                waterfallDepth = obj.App.General.plot.waterfall.Depth;
                if strcmp(taskSpec.Script.Observation.Type, 'Samples')
                    waterfallDepth = min([waterfallDepth, taskSpec.Script.Band(bandIdx).instrObservationSamples]);
                end

                obj.Tasks(idx).Bands(bandIdx).Waterfall = struct('idx', 0, 'Depth', waterfallDepth, 'Matrix', -1000 .* ones(waterfallDepth, dataPoints, 'single'));
            end

            resetTaskBands(obj, idx, 0)
        end

        %-----------------------------------------------------------------%
        function acquireGpsData(obj, taskIdx, receiverHandle, gpsHandle, timestamp)
            % O controle de erro do RECEPTOR se dá no método "runLoop".
            %
            % O controle de erro do GPS, por outro lado, se dá diretamente aqui,
            % nesta função, e é restrito ao caso em que o receptor é "External",
            % ou seja, não se trata de GPS embarcado no RECEPTOR, mas GPS 
            % conectado à porta USB do computador, por exemplo.
            %
            % Caso a tarefa seja do tipo "Drive-test", toda vez que for manifestada
            % uma desconexão, o app tentará reativar a conexao. Ou, em sendo uma tarefa
            % de outro tipo, o app tentará reativar a conexão toda vez que o contador de
            % erro atingir um múltiplo de "class.Constants.errorGPSCountTrigger".

            gps = model.GPS.DEFAULT;

            try
                switch obj.Tasks(taskIdx).TaskSpec.Script.GPS.Type
                    case 'Built-in'
                        receiverId = obj.Tasks(taskIdx).ReceiverId;
                        gps = model.GPS.fetchGPSCoordinates('Built-in', receiverHandle, receiverId);

                    case 'External'
                        gps = model.GPS.fetchGPSCoordinates('External', gpsHandle);
                        obj.Tasks(taskIdx).RetryPolicy.gps = struct('failureCount', 0, 'firstFailureAt', NaT, 'lastFailureAt', NaT);
                end

            catch ME
                obj.Tasks(taskIdx).LogEntries(end+1) = struct('level', 'error (GPS)', 'timestamp', char(timestamp), 'message', ME.message);

                if strcmp(obj.Tasks(taskIdx).TaskSpec.Script.GPS.Type, 'External')
                    recordFailure(obj, 'gps', taskIdx, timestamp)
                    notify(obj, 'ErrorRaised', model.TaskEventData(taskIdx, [], 'GPS'))

                    if contains(obj.Tasks(taskIdx).TaskSpec.Type, 'Drive-test') || ~mod(obj.Tasks(taskIdx).RetryPolicy.gps.failureCount, class.Constants.errorGPSCountTrigger)
                        reconnectAttempt(obj.App.gpsObj, gpsHandle.UserData.Config);
                    end
                end
            end

            applyGpsFix(obj, taskIdx, gps, timestamp)
        end

        %-----------------------------------------------------------------%
        function applyGpsFix(obj, taskIdx, gps, timestamp)
            if isempty(gps.TimeStamp)
                gps.TimeStamp = char(timestamp);
            end
            obj.Tasks(taskIdx).GPSLastFix = gps;

            notify(obj, 'GpsUpdated', model.TaskEventData(taskIdx, [], gps))
        end

        %-----------------------------------------------------------------%
        function switchAntenna(obj, taskIdx, bandIdx)
            switchName = obj.Tasks(taskIdx).TaskSpec.Antenna.Switch.Name;
            if ~ismember(switchName, {'EMSat', 'ERMx'})
                return
            end

            switch switchName
                case 'EMSat'
                    msgError = obj.App.EMSatObj.MatrixSwitch( ...
                        obj.Tasks(taskIdx).Bands(bandIdx).Antenna.SwitchPort, ...
                        obj.Tasks(taskIdx).TaskSpec.Antenna.Switch.OutputPort, ...
                        obj.Tasks(taskIdx).Bands(bandIdx).Antenna.LNBChannel, ...
                        obj.Tasks(taskIdx).Bands(bandIdx).Antenna.LNBIndex ...
                    );

                otherwise % 'ERMx'
                    msgError = obj.App.ERMxObj.MatrixSwitch( ...
                        obj.Tasks(taskIdx).Bands(bandIdx).Antenna.SwitchPort, ...
                        obj.Tasks(taskIdx).TaskSpec.Antenna.Switch.OutputPort ...
                    );
            end

            if ~isempty(msgError)
                error(msgError)
            end
        end

        %-----------------------------------------------------------------%
        function traceData = acquireSpectrumTrace(obj, taskIdx, bandIdx, receiverHandle, udpPortHandle, timestamp)
            timeout  = class.Constants.Timeout;
            acquired = false;

            receiverDriver = model.ReceiverDriver.create(obj.Tasks(taskIdx).TaskSpec.Receiver.Config, receiverHandle);
            if ~receiverDriver.IsStreaming
                traceSource = 'polling';
            elseif receiverDriver.IsLevelAzimuth
                traceSource = 'level+azimuth';
            else
                traceSource = 'streaming';
            end

            switch traceSource
                case 'polling' % Analisadores de espectro (R&S, KeySight, Tektronix, Anritsu)
                    acquisitionTic = tic;

                    while toc(acquisitionTic) < timeout
                        if strcmp(obj.Tasks(taskIdx).Status, 'Cancelamento solicitado')
                            error('TaskController:AcquisitionCancelled', ...
                                'Aquisição interrompida a pedido do usuário.')
                        end

                        try
                            if isa(receiverDriver, 'model.ReceiverDriverTSMW')
                                scriptBand = obj.Tasks(taskIdx).TaskSpec.Script.Band(bandIdx);
                                expectedTrace = struct( ...
                                    'DataPoints', obj.Tasks(taskIdx).Bands(bandIdx).DataPoints, ...
                                    'FreqStart', scriptBand.FreqStart, ...
                                    'FreqStop', scriptBand.FreqStop ...
                                );
                                traceData = fetchTraceData(receiverDriver, expectedTrace);
                            else
                                traceData = fetchTraceData(receiverDriver);
                            end

                            if strcmp(obj.Tasks(taskIdx).Status, 'Cancelamento solicitado')
                                error('TaskController:AcquisitionCancelled', ...
                                    'Aquisição interrompida a pedido do usuário.')
                            end

                            if numel(traceData) == obj.Tasks(taskIdx).Bands(bandIdx).DataPoints
                                if strcmp(obj.Tasks(taskIdx).TaskSpec.Receiver.Sync, 'Continuous Sweep') && ...
                                        ~isa(receiverDriver, 'model.ReceiverDriverTSMW')
                                    % Normaliza o traço de dados para calcular o hash de sincronização
                                    syncHash = Hash.sha1(traceData - min(traceData));

                                    if ~strcmp(obj.Tasks(taskIdx).Bands(bandIdx).SyncModeRef, syncHash)
                                        obj.Tasks(taskIdx).Bands(bandIdx).SyncModeRef = syncHash;
                                    else
                                        continue
                                    end
                                end

                                acquired = true;
                                break
                            end

                        catch
                        end
                    end

                case 'streaming' % R&S EB500: Tarefas ordinárias

                    taskInfo = struct( ...
                        'Type',       obj.Tasks(taskIdx).TaskSpec.Type, ...
                        'FreqStart',  obj.Tasks(taskIdx).TaskSpec.Script.Band(bandIdx).FreqStart, ...
                        'FreqStop',   obj.Tasks(taskIdx).TaskSpec.Script.Band(bandIdx).FreqStop, ...
                        'DataPoints', obj.Tasks(taskIdx).Bands(bandIdx).DataPoints, ...
                        'nDatagrams', obj.Tasks(taskIdx).Bands(bandIdx).Datagrams, ...
                        'udpPort',    obj.App.EB500Obj.udpPort ...
                    );

                    [traceData, acquired] = class.EB500Lib.DatagramRead_PSCAN(taskInfo, receiverHandle, udpPortHandle);

                case 'level+azimuth' % R&S EB500 - Tarefa "Drive-test (Level+Azimuth)"
                    taskInfo = struct( ...
                        'Type',       obj.Tasks(taskIdx).TaskSpec.Type, ...
                        'FreqCenter', (obj.Tasks(taskIdx).TaskSpec.Script.Band(bandIdx).FreqStart + obj.Tasks(taskIdx).TaskSpec.Script.Band(bandIdx).FreqStop)/2, ...
                        'FreqSpan',   obj.Tasks(taskIdx).TaskSpec.Script.Band(bandIdx).FreqStop - obj.Tasks(taskIdx).TaskSpec.Script.Band(bandIdx).FreqStart, ...
                        'DataPoints', obj.Tasks(taskIdx).Bands(bandIdx).DataPoints, ...
                        'udpPort',    obj.App.EB500Obj.udpPort ...
                    );

                    % O traceData gerado aqui, e apenas aqui, possui informações
                    % de nível, azimute e nota de qualidade do azimute. A dimensão
                    % dele é 1 (Height) x DataPoints (Width) x 3 (Depth).
                    [traceData, gps, acquired] = class.EB500Lib.DatagramRead_FFM(taskInfo, receiverHandle, udpPortHandle);

                    % No datagrama tem a informação de gps... então vamos aproveitar! :)
                    applyGpsFix(obj, taskIdx, gps, timestamp)
            end
            flush(receiverHandle)

            if acquired
                if obj.Tasks(taskIdx).Bands(bandIdx).FlipArray
                    traceData(:,:,1) = flip(traceData(:,:,1));
                end
            else
                error('ReceiverLib:TraceAcquisitionTimeout', ...
                    'Não foi lido corretamente o vetor de nível do receptor dentro do tempo limite (%.0f segundos).', timeout)
            end
        end

        %-----------------------------------------------------------------%
        function recordFailure(obj, errorType, taskIdx, timestamp)
            arguments
                obj
                errorType char {mustBeMember(errorType, {'receiver', 'gps'})}
                taskIdx (1, 1) double {mustBePositive}
                timestamp datetime
            end

            if isnat(obj.Tasks(taskIdx).RetryPolicy.(errorType).firstFailureAt)
                obj.Tasks(taskIdx).RetryPolicy.(errorType).firstFailureAt = timestamp;
            end

            obj.Tasks(taskIdx).RetryPolicy.(errorType).lastFailureAt = timestamp;
            obj.Tasks(taskIdx).RetryPolicy.(errorType).failureCount  = obj.Tasks(taskIdx).RetryPolicy.(errorType).failureCount + 1;
        end
    end

end
