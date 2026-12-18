import ca.uhn.fhir.context.FhirContext;
import com.fasterxml.jackson.databind.JsonNode;
import com.fasterxml.jackson.databind.ObjectMapper;
import com.fasterxml.jackson.databind.SerializationFeature;
import java.io.IOException;
import java.nio.file.Files;
import java.nio.file.Path;
import java.time.ZonedDateTime;
import java.util.*;
import java.util.stream.StreamSupport;
import org.apache.commons.lang3.tuple.Pair;
import org.cqframework.cql.cql2elm.*;
import org.hl7.elm.r1.FunctionDef;
import org.hl7.elm.r1.VersionedIdentifier;
import org.hl7.fhir.r4.model.*;
import org.opencds.cqf.cql.engine.data.CompositeDataProvider;
import org.opencds.cqf.cql.engine.execution.CqlEngine;
import org.opencds.cqf.cql.engine.execution.Environment;
import org.opencds.cqf.cql.engine.fhir.model.R4FhirModelResolver;
import org.opencds.cqf.cql.engine.retrieve.RetrieveProvider;
import org.opencds.cqf.cql.engine.runtime.Code;
import org.opencds.cqf.cql.engine.runtime.DateTime;
import org.opencds.cqf.cql.engine.runtime.Interval;
import org.opencds.cqf.cql.engine.terminology.CodeSystemInfo;
import org.opencds.cqf.cql.engine.terminology.TerminologyProvider;
import org.opencds.cqf.cql.engine.terminology.ValueSetInfo;

/**
 * Evaluate the original CQL with the CQFramework Java engine 3.29.0. Never reads the expected reports.
 * Arguments: one or more pairs of INPUT_DIR OUTPUT.json. Run it through reference-java.sh.
 */
public class Reference {
    static final String MAIN = "CMS130FHIRColorectalCancerScrn";
    static final List<String> LIBRARIES = List.of(
            MAIN, "AdultOutpatientEncounters", "Hospice", "PalliativeCare", "AdvancedIllnessandFrailty");
    static final ObjectMapper JSON = new ObjectMapper().enable(SerializationFeature.INDENT_OUTPUT);

    /** Expansions from the pinned CQFramework ValueSets, as "system|code". */
    record Terminology(Map<String, Set<String>> expansions) implements TerminologyProvider {
        static Terminology load(Path directory) throws IOException {
            var expansions = new HashMap<String, Set<String>>();
            try (var files = Files.newDirectoryStream(directory, "*.json")) {
                for (var file : files) {
                    JsonNode valueSet = JSON.readTree(file.toFile());
                    var codes = new HashSet<String>();
                    for (var entry : valueSet.at("/expansion/contains")) {
                        codes.add(entry.get("system").asText() + "|" + entry.get("code").asText());
                    }
                    expansions.put(valueSet.get("url").asText(), codes);
                }
            }
            return new Terminology(expansions);
        }

        boolean contains(String system, String code, String valueSet) {
            var codes = expansions.get(valueSet);
            if (codes == null) throw new IllegalArgumentException("Unknown ValueSet " + valueSet);
            return codes.contains(system + "|" + code);
        }

        @Override public boolean in(Code code, ValueSetInfo valueSet) {
            return contains(code.getSystem(), code.getCode(), valueSet.getId());
        }

        @Override public Iterable<Code> expand(ValueSetInfo valueSet) {
            var codes = expansions.get(valueSet.getId());
            if (codes == null) throw new IllegalArgumentException("Unknown ValueSet " + valueSet.getId());
            return codes.stream().map(value -> {
                int bar = value.lastIndexOf('|');
                return new Code().withSystem(value.substring(0, bar)).withCode(value.substring(bar + 1));
            }).toList();
        }

        @Override public Code lookup(Code code, CodeSystemInfo system) {
            throw new UnsupportedOperationException("lookup");
        }
    }

    /** Retrieve from one patient's resources by type and code. Profiles are not checked. */
    record Retrieve(List<Resource> resources, Terminology terminology, R4FhirModelResolver model)
            implements RetrieveProvider {
        @Override public Iterable<Object> retrieve(
                String context, String contextPath, Object contextValue, String dataType, String templateId,
                String codePath, Iterable<Code> codes, String valueSet, String datePath, String dateLowPath,
                String dateHighPath, Interval dateRange) {
            if (dateRange != null) throw new UnsupportedOperationException("Date filter on retrieve");
            var result = new ArrayList<Object>();
            for (var resource : resources) {
                if (!resource.fhirType().equals(dataType)) continue;
                if (codes == null && valueSet == null) result.add(resource);
                else if (codings(model.resolvePath(resource, codePath)).anyMatch(c -> matches(c, codes, valueSet))) {
                    result.add(resource);
                }
            }
            return result;
        }

        private java.util.stream.Stream<Coding> codings(Object value) {
            if (value instanceof Iterable<?> many) {
                return StreamSupport.stream(many.spliterator(), false).flatMap(this::codings);
            }
            if (value instanceof CodeableConcept concept) return concept.getCoding().stream();
            if (value instanceof Coding coding) return java.util.stream.Stream.of(coding);
            if (value == null || value instanceof Reference) return java.util.stream.Stream.empty();
            throw new UnsupportedOperationException("Code path value " + value.getClass());
        }

        private boolean matches(Coding coding, Iterable<Code> codes, String valueSet) {
            if (valueSet != null) return terminology.contains(coding.getSystem(), coding.getCode(), valueSet);
            for (var code : codes) {
                if (code.getCode().equals(coding.getCode()) && code.getSystem().equals(coding.getSystem())) return true;
            }
            return false;
        }
    }

    static Map<String, List<Resource>> patients(Path directory) throws IOException {
        var parser = FhirContext.forR4Cached().newJsonParser();
        var patients = new TreeMap<String, List<Resource>>();
        var others = new ArrayList<Resource>();
        try (var files = Files.newDirectoryStream(directory, "*.ndjson")) {
            for (var file : files) {
                for (var line : Files.readAllLines(file)) {
                    var resource = (Resource) parser.parseResource(line);
                    if (resource instanceof MeasureReport) throw new IOException("Expected report in clinical input");
                    if (resource instanceof Patient) {
                        patients.put(resource.getIdElement().getIdPart(), new ArrayList<>(List.of(resource)));
                    } else if (!(resource instanceof Practitioner)) {
                        others.add(resource);
                    }
                }
            }
        }
        for (var resource : others) {
            var property = resource.getNamedProperty(resource instanceof Coverage ? "beneficiary" : "subject");
            var owner = ((org.hl7.fhir.r4.model.Reference) property.getValues().get(0)).getReference();
            patients.get(owner.substring("Patient/".length())).add(resource);
        }
        return patients;
    }

    /** Keep false, null and an empty list distinct. */
    static Object plain(Object value) {
        if (value == null || value instanceof Boolean) return value;
        if (value instanceof Iterable<?> many) {
            var result = new ArrayList<>();
            many.forEach(item -> result.add(plain(item)));
            return result;
        }
        if (value instanceof Resource r) return r.fhirType() + "/" + r.getIdElement().getIdPart();
        throw new IllegalArgumentException("Unexpected result type " + value.getClass());
    }

    public static void main(String[] args) throws IOException {
        var source = Path.of("work/source/cqframework/input");
        var terminology = Terminology.load(source.resolve("vocabulary/valueset/external"));
        var options = new CqlCompilerOptions(
                CqlCompilerException.ErrorSeverity.Info, LibraryBuilder.SignatureLevel.All,
                CqlCompilerOptions.Options.EnableAnnotations, CqlCompilerOptions.Options.EnableLocators,
                CqlCompilerOptions.Options.EnableResultTypes, CqlCompilerOptions.Options.DisableListDemotion,
                CqlCompilerOptions.Options.DisableListPromotion);
        var libraries = new LibraryManager(new ModelManager(), options);
        libraries.getLibrarySourceLoader().registerProvider(new DefaultLibrarySourceProvider(source.resolve("cql")));
        var model = new R4FhirModelResolver();
        var evaluated = ZonedDateTime.parse("2026-12-31T12:00:00Z");
        var period = new Interval(
                new DateTime("2026-01-01T00:00:00.000", java.time.ZoneOffset.UTC), true,
                new DateTime("2027-01-01T00:00:00.000", java.time.ZoneOffset.UTC), false);
        for (int pair = 0; pair < args.length; pair += 2) {
            var values = new TreeMap<String, Map<String, Object>>();
            for (var patient : patients(Path.of(args[pair])).entrySet()) {
                var row = new LinkedHashMap<String, Object>();
                values.put(patient.getKey(), row);
                var provider = new CompositeDataProvider(model, new Retrieve(patient.getValue(), terminology, model));
                var engine = new CqlEngine(
                        new Environment(libraries, Map.of("http://hl7.org/fhir", provider), terminology),
                        Set.of(CqlEngine.Options.EnableExpressionCaching));
                for (var name : LIBRARIES) {
                    var id = new VersionedIdentifier().withId(name);
                    var names = new LinkedHashSet<String>();
                    for (var definition : libraries.resolveLibrary(id).getLibrary().getStatements().getDef()) {
                        var skip = definition instanceof FunctionDef || definition.getName().equals("Patient")
                                || definition.getName().startsWith("SDE ");
                        if (!skip) names.add(definition.getName());
                    }
                    var result = engine.evaluate(id, names, Pair.of("Patient", patient.getKey()),
                            Map.of("Measurement Period", period), null, evaluated);
                    for (var definition : names) {
                        row.put(name + "." + definition, plain(result.forExpression(definition).value()));
                    }
                }
            }
            var output = Path.of(args[pair + 1]);
            Files.createDirectories(output.toAbsolutePath().getParent());
            JSON.writeValue(output.toFile(), new TreeMap<>(Map.of(
                    "evaluator", "CQFramework Java engine 3.29.0", "terminology", "cqframework", "values", values)));
        }
    }
}
