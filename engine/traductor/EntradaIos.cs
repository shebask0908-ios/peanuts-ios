// Entrada exportada del traductor de shaders en iOS: el mismo
// dmsh_xlate_main(argc, argv, log) que libdmsh_xlate.so exporta en
// Android (packer/dmsh_xlate_android/Entry.cs del original), para
// que el backend del constructor lo llame igual en las dos
// plataformas. argv como el ejecutable de escritorio (argv[0] =
// archivo de trabajo JSON, argv[1] = carpeta de salida); lo que el
// ejecutable imprime va al archivo log (NULL: a ninguna parte).
// Varios hilos pueden llamarlo a la vez: cada llamada escribe en su
// log. Devuelve el código de salida de Main; una excepción que
// escape devuelve 70.
//
// Diferencia con Android: no hay Sha256.cs. En bionic .NET buscaba
// OpenSSL para SHA256 y Android no lo trae; en Apple usa
// CommonCrypto y la implementación del framework basta.
using System;
using System.Diagnostics.CodeAnalysis;
using System.Globalization;   // r240 (r238 03-9): cultura invariante del log
using System.IO;
using System.Reflection;
using System.Runtime.InteropServices;
using System.Text;
using System.Threading;
using System.Threading.Tasks;

static unsafe class DmshXlateEntradaIos
{
    // r240 (r238 03-9): el StreamWriter del log tomaba la cultura del
    // proceso: un numero formateado por Console (WriteLine(float),
    // WriteLine("{0}", x)) salia con coma decimal segun el locale del
    // telefono, y si Main formatea algo mas que el log por Console la
    // salida dependia del locale. Envoltorio con FormatProvider
    // invariante: las formas con formato/numericas del TextWriter base
    // formatean con el y escriben por las primitivas de abajo; el
    // salto de linea se sigue heredando como antes (r135/r189).
    sealed class EscritorInvariante : TextWriter
    {
        readonly StreamWriter _dentro;
        public EscritorInvariante(StreamWriter dentro) => _dentro = dentro;
        public override IFormatProvider FormatProvider => CultureInfo.InvariantCulture;
        public override Encoding Encoding => _dentro.Encoding;
        public override string NewLine { get => _dentro.NewLine; set { if (value != null) _dentro.NewLine = value; } }
        public override void Write(char c) => _dentro.Write(c);
        public override void Write(ReadOnlySpan<char> buffer) => _dentro.Write(buffer);
        public override void Write(string s) => _dentro.Write(s);
        public override void Write(char[] buffer, int index, int count) => _dentro.Write(buffer, index, count);
        public override void WriteLine() => _dentro.WriteLine();
        public override void WriteLine(string s) => _dentro.WriteLine(s);
        public override void WriteLine(ReadOnlySpan<char> buffer) => _dentro.WriteLine(buffer);
        // r241 (03-4): sin estos, el base partia WriteLine(char) y
        // las formas char[] en Write + WriteLine sobre el interior:
        // la atomicidad de una sola llamada que PorHilo gano en
        // r169/r170 se perdia al envolver, y un dispose entre ambas
        // dejaba la linea sin salto. Directo al interior, como el
        // StreamWriter que era el destino antes de r240; las formas
        // numericas/con formato siguen por el base invariante.
        public override void WriteLine(char value) => _dentro.WriteLine(value);
        public override void WriteLine(char[] buffer) => _dentro.WriteLine(buffer);
        public override void WriteLine(char[] buffer, int index, int count) => _dentro.WriteLine(buffer, index, count);
        public override void Flush() => _dentro.Flush();
        protected override void Dispose(bool disposing) { if (disposing) _dentro.Dispose(); base.Dispose(disposing); }
    }

    sealed class PorHilo : TextWriter
    {
        // AsyncLocal, no [ThreadStatic] (r102): si Main paraleliza con
        // Task/ThreadPool, el contexto fluye a los trabajadores y su
        // salida llega al log de esta llamada; con ThreadStatic los
        // trabajadores veían Actual == null y lo impreso se perdía.
        static readonly AsyncLocal<TextWriter> _actual = new();
        public static TextWriter Actual
        {
            get => _actual.Value;
            set => _actual.Value = value;
        }
        // r155 (03-6): los getters y el setter de NewLine tocaban el
        // destino fuera de Seguro: un destino ya dispuesto (trabajador
        // que sobrevive a Main) lanzaba ObjectDisposedException al leer
        // Console.Out.Encoding/FormatProvider/NewLine y tumbaba a quien
        // solo preguntaba, como un print antes de r111. Mismo descarte.
        public override Encoding Encoding { get { try { return Actual?.Encoding ?? Encoding.UTF8; } catch (Exception e) when (EsDescartable(e)) { return Encoding.UTF8; } } }   // r150 (03-6): el destino manda, como FormatProvider/NewLine
        // r123 (03-5): WriteLine con formato a traves del escritor
        // compartido usaba la cultura por defecto, no la del destino.
        public override IFormatProvider FormatProvider { get { try { return Actual?.FormatProvider ?? base.FormatProvider; } catch (Exception e) when (EsDescartable(e)) { return base.FormatProvider; } } }
        // r243 (03-3): bajo presion de memoria un print podia lanzar
        // OutOfMemoryException (formatear/asignar en el destino) y
        // escapaba a Main (70) o al trabajador: el log se descarta
        // igual que con disco lleno (r111), la traduccion sigue si
        // puede; si el OOM es real, Main lo encontrara en su trabajo,
        // no en un print.
        static bool EsDescartable(Exception e) => e is ObjectDisposedException || e is IOException
            || e is ArgumentException || e is UnauthorizedAccessException
            || e is NotSupportedException || e is InvalidOperationException || e is FormatException
            || e is OutOfMemoryException;
        // r114: NewLine no se reenviaba: fijar Console.Out.NewLine lo
        // guardaba PorHilo, pero WriteLine escribia con el salto del
        // destino (el del StreamWriter), no el fijado.
        // r189 (03-8): fijar NewLine sin destino (llamada sin log)
        // lo guardaba en el base compartido, pero Ejecutar hereda el
        // salto de anterior/_outOriginal y nunca de ahi: el fijado
        // se perdia para la siguiente llamada. Se recuerda aparte y
        // Ejecutar lo usa tras anterior y antes del original.
        public static volatile string SaltoSinDestino;   // r191 (03-9): escrito/leido por llamadas concurrentes sin lock; referencia volatil, ultimo escritor gana
        public override string NewLine
        {
            get { try { return Actual?.NewLine ?? base.NewLine; } catch (Exception e) when (EsDescartable(e)) { return base.NewLine; } }   // r155 (03-6)
            set { if (value == null) return;   /* r228 (03-10): NewLine=null lanzaba ArgumentException (descartable) pero ya habia borrado SaltoSinDestino: la siguiente llamada heredaba el salto original, no el recordado */ var destino = Actual; SaltoSinDestino = value; try { if (destino != null) destino.NewLine = value; else base.NewLine = value; } catch (Exception e) when (EsDescartable(e)) { } }   // r193 (03-8): fijado con destino, SaltoSinDestino quedaba el viejo y la siguiente llamada sin anterior lo heredaba; r217 (03-2): recordarlo antes del destino, si este ya estaba dispuesto el salto fijado se perdia igual
        }
        // Un trabajador que sobreviva a Main escribe tras disponer el
        // log: se descarta en silencio, como antes con ThreadStatic,
        // en vez de tumbar ese hilo con ObjectDisposedException.
        static void Seguro(Action<TextWriter> escribir)
        {
            var destino = Actual;
            if (destino == null) return;
            try { escribir(destino); }
            catch (ObjectDisposedException) { }
            // r111: un IOException al escribir el log (disco lleno)
            // escapaba a Main y tumbaba la traduccion (70) o al
            // trabajador: el log se descarta, la traduccion sigue.
            catch (IOException) { }
            // r115 (03-6): Write(char[], index, count) con nulo o rango
            // invalido lanzaba ArgumentNull/OutOfRange desde el destino
            // y escapaba a Main (70) por un print; el TextWriter base
            // trata el nulo como no-op. El log se descarta igual.
            catch (ArgumentException) { }
            // r133 (03-5): un destino que lanza estas (stream
            // cerrado por otro lado, escritor no soportado) escapaba
            // a Main y devolvia 70 por un print, como el IOException
            // de r111. El log se descarta igual.
            catch (UnauthorizedAccessException) { }
            catch (NotSupportedException) { }
            catch (InvalidOperationException) { }
            // r150 (03-6): el formateo de Write/WriteLine con formato
            // y el ToString de Write(object) lanzaban FormatException
            // (y lo que lance un ToString ajeno no se traga: solo el
            // formato) antes de llegar a Seguro en las formas del
            // base, y escapaba a Main (70) por un print.
            catch (FormatException) { }
            catch (OutOfMemoryException) { }   // r243 (03-3)
        }
        // r316: CS9108, un ReadOnlySpan (ref-like) no se puede
        // capturar en la lambda de Seguro; misma proteccion sin lambda.
        void SeguroSpan(ReadOnlySpan<char> buffer, bool salto)
        {
            var destino = Actual;
            if (destino == null) return;
            try { if (salto) destino.WriteLine(buffer); else destino.Write(buffer); }
            catch (ObjectDisposedException) { }
            catch (IOException) { }
            catch (ArgumentException) { }
            catch (UnauthorizedAccessException) { }
            catch (NotSupportedException) { }
            catch (InvalidOperationException) { }
            catch (FormatException) { }
            catch (OutOfMemoryException) { }
        }
        public override void Write(char c) => Seguro(d => d.Write(c));
        // r120 (03-8): el span va directo al destino con Seguro, sin
        // depender de que el base lo copie a un char[] prestado.
        public override void Write(ReadOnlySpan<char> buffer) => SeguroSpan(buffer, false);
        public override void Write(string s) => Seguro(d => d.Write(s));
        public override void Write(char[] buffer, int index, int count)
        {
            // r115 (03-6): nulo/rango invalido = no-op, sin escribir
            // nada (como el base con Write(char[]) nulo).
            if (buffer == null || index < 0 || count < 0 ||
                index > buffer.Length - count) return;
            Seguro(d => d.Write(buffer, index, count));
        }
        public override void WriteLine() => Seguro(d => d.WriteLine());
        public override void WriteLine(string s) => Seguro(d => d.WriteLine(s));
        // r169 (03-9): sin estos overrides el base hacia Write +
        // WriteLine en dos llamadas Seguro: si el destino se
        // disponia entre ambas, quedaba la linea sin salto (o el
        // salto sin linea). Una sola llamada al destino, como
        // WriteLineAsync(ReadOnlyMemory) de r122.
        public override void WriteLine(ReadOnlySpan<char> buffer) => SeguroSpan(buffer, true);
        public override void WriteLine(char[] buffer)
        {
            if (buffer == null) { WriteLine(); return; }
            Seguro(d => d.WriteLine(buffer));
        }
        // r170 (03-1): residual de r169 (03-9): las formas
        // WriteLine(char[], index, count) y las primitivas seguian
        // en el base (Write + WriteLine, dos llamadas Seguro): si
        // el destino se disponia entre ambas quedaba la linea sin
        // salto o el salto sin linea. Una sola llamada, como el
        // resto; rango invalido/nulo escribe solo el salto, como
        // WriteLineAsync(char[], index, count) de r134.
        public override void WriteLine(char[] buffer, int index, int count)
        {
            if (buffer == null || index < 0 || count < 0 ||
                index > buffer.Length - count) { WriteLine(); return; }
            Seguro(d => d.WriteLine(buffer, index, count));
        }
        public override void WriteLine(bool value) => Seguro(d => d.WriteLine(value));
        public override void WriteLine(char value) => Seguro(d => d.WriteLine(value));
        public override void WriteLine(int value) => Seguro(d => d.WriteLine(value));
        public override void WriteLine(uint value) => Seguro(d => d.WriteLine(value));
        public override void WriteLine(long value) => Seguro(d => d.WriteLine(value));
        public override void WriteLine(ulong value) => Seguro(d => d.WriteLine(value));
        public override void WriteLine(float value) => Seguro(d => d.WriteLine(value));
        public override void WriteLine(double value) => Seguro(d => d.WriteLine(value));
        public override void WriteLine(decimal value) => Seguro(d => d.WriteLine(value));
        // r150 (03-6): las formas con formato/objeto del base
        // formatean fuera de Seguro; delegar en el destino dentro.
        public override void Write(object value) => Seguro(d => d.Write(value));
        public override void WriteLine(object value) => Seguro(d => d.WriteLine(value));
        public override void Write(string format, object arg0) => Seguro(d => d.Write(format, arg0));
        public override void Write(string format, object arg0, object arg1) => Seguro(d => d.Write(format, arg0, arg1));
        public override void Write(string format, object arg0, object arg1, object arg2) => Seguro(d => d.Write(format, arg0, arg1, arg2));
        public override void Write(string format, params object[] arg) => Seguro(d => d.Write(format, arg));
        public override void WriteLine(string format, object arg0) => Seguro(d => d.WriteLine(format, arg0));
        public override void WriteLine(string format, object arg0, object arg1) => Seguro(d => d.WriteLine(format, arg0, arg1));
        public override void WriteLine(string format, object arg0, object arg1, object arg2) => Seguro(d => d.WriteLine(format, arg0, arg1, arg2));
        public override void WriteLine(string format, params object[] arg) => Seguro(d => d.WriteLine(format, arg));
        // r120 (03-8): las formas async del TextWriter base no pasan
        // por Seguro: WriteAsync(char[] nulo/rango) lanzaba
        // ArgumentNull/OutOfRange al que espera el Task (Main, 70 por
        // un print) y FlushAsync del base no vacia el destino. Como
        // las sincronas: se escribe acotado y el Task ya viene hecho.
        public override Task WriteAsync(char c) { Write(c); return Task.CompletedTask; }
        public override Task WriteAsync(string s) { Write(s); return Task.CompletedTask; }
        public override Task WriteAsync(char[] buffer, int index, int count) { Write(buffer, index, count); return Task.CompletedTask; }
        // r122 (03-9): con el token cancelado no se escribia/vaciaba
        // pero se devolvia Task.CompletedTask: quien espera creia que
        // si. El contrato de TextWriter es tarea cancelada.
        public override Task WriteAsync(ReadOnlyMemory<char> buffer, CancellationToken cancellationToken = default)
        { if (cancellationToken.IsCancellationRequested) return Task.FromCanceled(cancellationToken); Seguro(d => d.Write(buffer.Span)); return Task.CompletedTask; }
        public override Task WriteLineAsync() { WriteLine(); return Task.CompletedTask; }
        // r189 (03-7): residual de r185 en async: sin este override
        // el base hacia WriteAsync(char) + WriteLineAsync en dos
        // llamadas Seguro y, si el destino se disponia entre ambas,
        // quedaba el caracter sin salto. Una sola llamada.
        public override Task WriteLineAsync(char value) { WriteLine(value); return Task.CompletedTask; }
        // r185 (03-8): residual de r169/r170 en async: sin este
        // override el base hacia WriteAsync + WriteLineAsync en dos
        // llamadas Seguro y, si el destino se disponia entre ambas,
        // quedaba la linea sin salto (o el salto sin linea).
        // r315: TextWriter no declara WriteLineAsync(char[]) virtual
        // (CS0506 en CI r314); metodo propio, sin override.
        public Task WriteLineAsync(char[] buffer) { WriteLine(buffer); return Task.CompletedTask; }
        public override Task WriteLineAsync(string s) { WriteLine(s); return Task.CompletedTask; }
        public override Task WriteLineAsync(char[] buffer, int index, int count)
        {
            // r134 (03-6): nulo/rango invalido perdia tambien el salto
            // de linea; la forma sincrona (base: Write no-op + WriteLine)
            // si lo escribe. Mismo resultado por las dos vias.
            if (buffer == null || index < 0 || count < 0 ||
                index > buffer.Length - count) { WriteLine(); return Task.CompletedTask; }
            Seguro(d => d.WriteLine(buffer, index, count)); return Task.CompletedTask;
        }
        public override Task WriteLineAsync(ReadOnlyMemory<char> buffer, CancellationToken cancellationToken = default)
        { if (cancellationToken.IsCancellationRequested) return Task.FromCanceled(cancellationToken); Seguro(d => d.WriteLine(buffer.Span)); return Task.CompletedTask; }   // r122 (03-9)
        public override Task FlushAsync() { Flush(); return Task.CompletedTask; }
        public override Task FlushAsync(CancellationToken cancellationToken)
        { if (cancellationToken.IsCancellationRequested) return Task.FromCanceled(cancellationToken); Flush(); return Task.CompletedTask; }   // r122 (03-9)
        // r113: sin Flush, Console.Out.Flush() no llegaba al log y
        // lo impreso quedaba en el buffer hasta disponer al final.
        public override void Flush() => Seguro(d => d.Flush());
        // r122 (03-9): PorHilo es la instancia compartida instalada
        // como Console.Out/Error y reinstalada en cada llamada. Si Main
        // dispone Console.Out, el envoltorio sincronizado disponia el
        // compartido y metodos del base (WriteLine con formato) podian
        // lanzar ObjectDisposedException en llamadas posteriores. Su
        // vida es la del proceso; el destino de cada llamada se dispone
        // aparte en Ejecutar. Dispose es no-op.
        protected override void Dispose(bool disposing) { }
        // r180 (03-8): DisposeAsync del base llamaba a Dispose (no-op
        // aqui) sin vaciar el destino, a diferencia de FlushAsync:
        // quien esperaba el DisposeAsync creia el log vaciado y lo
        // impreso quedaba en el buffer del destino hasta disponerlo.
        public override ValueTask DisposeAsync() { Flush(); return default; }
        // r185 (03-7): residual de r180 (03-8): Close() del base
        // llamaba a Dispose (no-op aqui) sin vaciar el destino, como
        // DisposeAsync antes de r180. Cerrar vacia, no dispone el
        // compartido (su vida es la del proceso, r122).
        public override void Close() { Flush(); }
    }

    // Main se resuelve perezosamente dentro del try de Ejecutar (r102):
    // como inicializador estático, un GetMethod que devolviera null
    // lanzaba TypeInitializationException en cada llamada, fuera de
    // todo catch, en vez de devolver 70 como promete el contrato.
    static Func<string[], int> _main;
    static readonly object UnaVez = new();
    // r104: la instancia compartida se repone en cada llamada. Antes
    // se instalaba una sola vez: si otro código del proceso (el host,
    // otra librería, el propio Main) sustituía el escritor de
    // consola, la salida dejaba de ir al log de cada llamada en
    // silencio. Console.Out no devuelve la instancia tal cual
    // (SetOut la envuelve sincronizada), así que no hay identidad
    // que comprobar: reinstalar el mismo PorHilo es inocuo, su
    // enrutado AsyncLocal no cambia.
    static readonly PorHilo Compartido = new();
    // r116 (03-4): los escritores originales del proceso y cuantas
    // llamadas activas hay. Antes Compartido quedaba instalado para
    // siempre y, fuera de una traduccion (Actual null), todo
    // Console.WriteLine del host se descartaba en silencio.
    static TextWriter _outOriginal;
    static TextWriter _errOriginal;
    // r137 (03-8): los envoltorios sincronizados que SetOut/SetError
    // instalaron por nosotros la ultima vez. Si el host sustituye
    // Console.Out/Error durante una traduccion, SalirConsola no debe
    // pisar su escritor nuevo restaurando el original de antes.
    static TextWriter _outInstalado;
    static TextWriter _errInstalado;
    static int _activas;

    static void EntrarConsola()
    {
        lock (UnaVez)
        {
            // r117 (03-8): si SetOut/SetError lanzaba a mitad, _activas
            // no se habia incrementado y Ejecutar no llamaba a
            // SalirConsola (entro seguia false): Compartido quedaba
            // instalado para siempre y la consola del host se perdia,
            // justo lo que r116 cerraba. Contar antes de instalar y,
            // si algo lanza, deshacer la entrada entera.
            bool primera = _activas == 0;
            if (primera)
            {
                _outOriginal = Console.Out;
                _errOriginal = Console.Error;
                // r192 (03-2): sin limpiar, un SetOut/SetError que
                // lanza antes de registrar su envoltorio dejaba el
                // instalado de una sesion anterior y el catch no
                // restauraba (Compartido quedaba para siempre).
                _outInstalado = null;
                _errInstalado = null;
            }
            _activas++;
            try
            {
                // r104: reponer Compartido en cada llamada, por si otro
                // codigo sustituyo el escritor entretanto.
                Console.SetOut(Compartido);
                _outInstalado = Console.Out;
                Console.SetError(Compartido);
                _errInstalado = Console.Error;
            }
            catch
            {
                if (--_activas == 0)
                {
                    // r192 (03-2): instalado null = el intento no llego
                    // a registrar envoltorio: restaurar el original
                    // (si SetOut no instalo, es el que ya hay).
                    try { if (_outOriginal != null && (_outInstalado == null || Console.Out == _outInstalado)) Console.SetOut(_outOriginal); } catch { }
                    try { if (_errOriginal != null && (_errInstalado == null || Console.Error == _errInstalado)) Console.SetError(_errOriginal); } catch { }
                    _outOriginal = null;
                    _errOriginal = null;
                    _outInstalado = null;
                    _errInstalado = null;
                }
                throw;
            }
        }
    }

    static void SalirConsola()
    {
        lock (UnaVez)
        {
            if (--_activas == 0)
            {
                // r137 (03-8): restaurar solo si el escritor actual
                // sigue siendo el nuestro; si el host lo sustituyo
                // entretanto, el suyo se queda.
                // r118 (03-9): SalirConsola corre en el finally de
                // Ejecutar (UnmanagedCallersOnly): si SetOut lanzaba,
                // Error no se restauraba, los originales no se
                // limpiaban y la excepcion cruzaba el limite nativo.
                // Restaurar cada uno por separado y no lanzar nunca,
                // como ya hace el deshacer de EntrarConsola (r117).
                try { if (_outOriginal != null && Console.Out == _outInstalado) Console.SetOut(_outOriginal); } catch { }
                try { if (_errOriginal != null && Console.Error == _errInstalado) Console.SetError(_errOriginal); } catch { }
                _outOriginal = null;
                _errOriginal = null;
                _outInstalado = null;
                _errInstalado = null;
            }
        }
    }

    static Func<string[], int> ResolverMain()
    {
        lock (UnaVez)
        {
            if (_main == null)
            {
                // r158 (03-4): sin tipos, una sobrecarga Main() junto a
                // Main(string[]) lanzaba AmbiguousMatchException en
                // cada llamada (70 siempre) en vez de resolver la suya.
                var metodo = typeof(SwshXlate).GetMethod(
                    "Main", BindingFlags.Static | BindingFlags.NonPublic,
                    null, new[] { typeof(string[]) }, null);
                if (metodo == null) return null;
                _main = (Func<string[], int>)metodo.CreateDelegate(
                    typeof(Func<string[], int>));
            }
            return _main;
        }
    }

    // Main es privado y solo se alcanza por reflexión: en Android el
    // csproj es Exe y Main es raíz del trimmer, pero aquí es Library
    // desde el principio. DynamicDependency lo enraíza explícitamente
    // en vez de depender de que ILLink reconozca el GetMethod.
    // r143 (03-6): PtrToStringUTF8 sustituye el UTF-8 invalido por
    // U+FFFD: una ruta artesanal con bytes no UTF-8 abria otro JSON/
    // carpeta en silencio. Decodificacion estricta y acotada; el
    // invalido es ArgumentException (argv: 70; log: sin log, r111).
    static string Utf8Estricto(byte* p)
    {
        int n = 0;
        while (n <= 65536 && p[n] != 0) n++;
        if (n > 65536) throw new ArgumentException("argumento demasiado largo");
        return new UTF8Encoding(false, true).GetString(p, n);
    }

    [DynamicDependency("Main", typeof(SwshXlate))]
    [UnmanagedCallersOnly(EntryPoint = "dmsh_xlate_main")]
    static int Ejecutar(int argc, byte** argv, byte* log)
    {
        TextWriter anterior = null;
        TextWriter propio = null;
        bool entro = false;
        try
        {
            // r123 (03-5): sin cota, un argc enorme intentaba
            // asignar string[argc] (OOM) en vez de devolver 70.
            // r187 (03-10): estos fallos devolvian 70 sin una linea
            // en el log (propio aun no abierto): lanzar, y el catch
            // abre el log solo para dejar el motivo.
            if (argc < 0 || argc > 1024 || (argc > 0 && argv == null))
                throw new ArgumentException("argc/argv invalidos");
            EntrarConsola(); entro = true;   // r116 (03-4)
            var main = ResolverMain();
            if (main == null) throw new InvalidOperationException("SwshXlate.Main no encontrado");   // r187 (03-10)
            var args = new string[argc];
            for (int i = 0; i < argc; i++)
            {
                if (argv[i] == null) throw new ArgumentException("argv nulo");   // r187 (03-10)
                args[i] = Utf8Estricto(argv[i]);   // r143 (03-6)
            }
            // Guardar/restaurar el escritor anterior (r102): una llamada
            // reentrante en el mismo hilo pisaba Actual y su finally
            // disponía el StreamWriter de la llamada exterior.
            anterior = PorHilo.Actual;
            // r111: si el log no se puede abrir, se traduce sin log
            // en vez de devolver 70 sin haber traducido nada.
            try
            {
                propio = log != null
                    ? new EscritorInvariante(new StreamWriter(Utf8Estricto(log), false))   // r143 (03-6); r240 (r238 03-9): cultura invariante
                    : null;
                /* r135 (03-6): el NewLine fijado en el escritor original
                 * de la consola no llegaba al log (StreamWriter nuevo con
                 * el salto por defecto): fijarlo antes de traducir se
                 * perdia. El log hereda el de Console.Out original. */
                if (propio != null)
                {
                    // r157 (03-9): un anterior ya dispuesto lanzaba al
                    // leer su NewLine y el catch tiraba el log entero
                    // en vez de caer al salto del original.
                    string salto = null;
                    try { salto = anterior?.NewLine; } catch (Exception e) when (e is ObjectDisposedException || e is IOException || e is InvalidOperationException || e is NotSupportedException || e is UnauthorizedAccessException || e is ArgumentException) { }
                    if (salto == null) salto = PorHilo.SaltoSinDestino;   // r189 (03-8)
                    if (salto == null) lock (UnaVez) { try { salto = _outOriginal?.NewLine; } catch (Exception e) when (e is ObjectDisposedException || e is IOException || e is InvalidOperationException || e is NotSupportedException || e is UnauthorizedAccessException || e is ArgumentException) { } }
                    if (salto != null) propio.NewLine = salto;
                }
            }
            // r112: ruta vacia/invalida lanza ArgumentException, no
            // IOException: escapaba y devolvia 70 sin traducir.
            // r141 (03-5): el mismo conjunto que Seguro (r133/r139):
            // un StreamWriter/NewLine que lanza NotSupported,
            // InvalidOperation u ObjectDisposed escapaba igual y
            // devolvia 70 sin traducir por no poder abrir el log.
            // r246 (03-5): un OOM al crear el escritor del log escapaba
            // al catch exterior (70 sin traducir), contra r111/r243: el
            // log se descarta y la traduccion sigue; si el OOM es real,
            // Main lo encontrara en su trabajo.
            catch (Exception e) when (e is IOException || e is UnauthorizedAccessException || e is ArgumentException
                || e is NotSupportedException || e is InvalidOperationException || e is ObjectDisposedException
                || e is OutOfMemoryException)
            {
                try { propio?.Dispose(); } catch { }   // r141 (03-5): creado y luego NewLine lanzo: no dejar el handle
                propio = null;
            }
            PorHilo.Actual = propio;
            // r188 (03-9): log pedido pero no abierto (ruta invalida,
            // disco): se traducia sin log en silencio y lo impreso se
            // descartaba (Actual null); el llamante no sabia que el
            // log que pidio no existe. Una linea al Error original,
            // sin ecoar la ruta; la traduccion sigue (r111).
            if (log != null && propio == null)
            {
                TextWriter err;
                lock (UnaVez) { err = _errOriginal; }
                try { err?.WriteLine("[RED] dmsh_xlate: the log could not be opened; translating without a log"); } catch { }
            }
            if (args.Length == 1 && args[0] == "--tree-sha")
            {
                string sha = "none";
                bool shaValida = false;
                // r119 (03-9): leer el recurso podia lanzar (IOException
                // del manifiesto) y --tree-sha devolvia 70 por el catch
                // exterior en vez de 1 con "none", como un sha invalido.
                try
                {
                using var t = typeof(DmshXlateEntradaIos).Assembly
                    .GetManifestResourceStream("tree");
                if (t != null)
                {
                    using var lector = new StreamReader(t);
                    // r121 (03-10): ReadToEnd cargaba entero un recurso
                    // corrupto/enorme antes de rechazarlo; el sha valido
                    // son 16 hex. Lectura acotada: mas de 64 caracteres
                    // ya no puede serlo (16 hex + blancos de sobra).
                    var trozo = new char[32];
                    int total = 0, leidos;
                    var crudo = new System.Text.StringBuilder();
                    while ((leidos = lector.Read(trozo, 0, trozo.Length)) > 0)
                    {
                        total += leidos;
                        if (total > 64) { crudo.Clear(); break; }
                        crudo.Append(trozo, 0, leidos);
                    }
                    sha = total > 64 ? "none" : crudo.ToString().Trim();
                    // r113: recurso vacio o con varias lineas devolvia 0
                    // escribiendo "" o lineas extra como si fuera el sha.
                    // r114: "none" (el centinela de fallo) o basura no
                    // hex se aceptaban como sha valido con retorno 0.
                    // r116 (03-5): la longitud del digest que escribe
                    // xlate_tree.py y que la puerta de CI exige para
                    // tree.sha es 16 hex en minuscula; un recurso
                    // truncado a "abc" se anunciaba como sha valido.
                    shaValida = sha.Length == 16;
                    foreach (char c in sha)
                        if (!((c >= '0' && c <= '9') || (c >= 'a' && c <= 'f')))
                            shaValida = false;
                    if (!shaValida) sha = "none";
                }
                }
                // r156 (03-10): el conjunto era mas estrecho que el de
                // Seguro/el log: ObjectDisposed/Unauthorized/NotSupported
                // al leer el recurso escapaban al catch exterior y
                // --tree-sha devolvia 70 en vez de 1 con "none".
                // r246 (03-5): el conjunto seguia mas estrecho que el de
                // Seguro (r150/r243): Format/OOM al leer el recurso
                // escapaban y --tree-sha devolvia 70 en vez de 1/"none".
                catch (Exception e) when (e is IOException || e is InvalidOperationException || e is ArgumentException
                    || e is ObjectDisposedException || e is UnauthorizedAccessException || e is NotSupportedException
                    || e is FormatException || e is OutOfMemoryException)
                {
                    sha = "none"; shaValida = false;
                }
                // r112: WriteLine directo sobre el StreamWriter: un
                // IOException del log (disco lleno) escapaba al catch
                // exterior y --tree-sha devolvia 70 en vez de 0/1.
                try { PorHilo.Actual?.WriteLine(sha); }
                catch (Exception e) when (e is IOException || e is ObjectDisposedException
                    || e is UnauthorizedAccessException || e is NotSupportedException
                    || e is InvalidOperationException || e is ArgumentException
                    || e is FormatException || e is OutOfMemoryException) { }   // r139 (03-10): como Seguro, un print no cambia el 0/1; r246 (03-5): idem Format/OOM de Seguro
                return shaValida ? 0 : 1;   // r113
            }
            return main(args);
        }
        catch (Exception e)
        {
            // r156 (03-10): sin log propio, el error se escribia en el
            // Actual de la llamada exterior (reentrante) como si fuera
            // suyo; solo el log de esta llamada recibe su error.
            try
            {
                // r187 (03-10): si el fallo fue antes de abrir el log
                // (argc/argv/Main/UTF-8), propio es null y el motivo
                // se perdia: abrirlo ahora solo para esta linea. Si
                // la apertura ya fallo antes, reintentar no crea nada.
                // r243 (03-4): con OOM, "[RED] dmsh_xlate: " + e
                // formatea la excepcion entera (asigna, puede lanzar
                // otro OOM dentro del catch y cruzar el limite
                // nativo) y abrir el log tarde asigna otro escritor:
                // literal fijo sin asignar si ya hay log propio, y
                // sin abrir uno nuevo si no lo hay. El 70 es la senal.
                if (e is OutOfMemoryException)
                {
                    try { propio?.WriteLine("[RED] dmsh_xlate: out of memory"); } catch { }
                }
                else if (propio != null) propio.WriteLine("[RED] dmsh_xlate: " + e);
                else if (log != null)
                    // Escritor local, no propio: el finally restaura
                    // Actual comparando con propio y no debe ver otro.
                    using (var tarde = new EscritorInvariante(new StreamWriter(Utf8Estricto(log), false)))   // r240 (r238 03-9)
                        tarde.WriteLine("[RED] dmsh_xlate: " + e);
            }
            catch { /* el log tampoco va: el 70 es la señal */ }
            return 70;
        }
        finally
        {
            // Solo se restaura si nadie más cambió Actual entretanto
            // (un trabajador que siga vivo conserva el suyo) y solo se
            // dispone el escritor de esta llamada.
            if (PorHilo.Actual == propio) PorHilo.Actual = anterior;
            try { propio?.Dispose(); } catch { /* r103: flush al cerrar no debe tumbar el hilo nativo */ }
            if (entro) SalirConsola();   // r116 (03-4): la ultima activa restaura la consola del host
        }
    }
}
