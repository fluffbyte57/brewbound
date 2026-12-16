local SG = require(game:GetService("ReplicatedStorage").SceneGeneration.SG)
local Attributes = {BeamColor=Color3.fromRGB(56,34,26), WallMaterial="Plaster"}
return {
	Attributes = Attributes,
	Schema = { BeamColor = { shape = false }, WallMaterial = { shape = false } },
	OnGenerate = function(parameters, container)
		SG.into(container, function()
			        local A=SG.attributes({BeamColor=Color3.fromRGB(56,34,26), WallMaterial="Plaster"})
			        SG.group("Cutaway Tower Room",nil,function()
			            SG.box(44,0.5,10,SG.pos(0,0.25,-30),"floor")
			            SG.style(nil,A.WallMaterial)
			            SG.box(44,11.5,0.4,SG.pos(0,6.25,-34.8),"plaster")
			            SG.boxes({
			                0.4,11.5,2, -21.8,6.25,-34,"plaster",
			                0.4,11.5,2, 21.8,6.25,-34,"plaster",
			                44,0.45,0.6, 0,0.8,-34.55,"edge",
			                44,0.55,0.75, 0,11.65,-34.5,"edge",
			                44,0.35,0.5, 0,8.95,-34.5,"wood"
			            })
			            for _,x in ipairs({-21.6,-13.6,-6,3,14,21.6}) do
			                SG.style(A.BeamColor,"Wood")
			                SG.box(0.5,11.4,0.65,SG.pos(x,6.2,-34.5))
			            end
			            for x=-20,20,4 do
			                for _,z in ipairs({-25.5,-30.5}) do
			                    SG.box(0.09,0.025,0.09,SG.pos(x,0.515,z),"iron")
			                end
			            end
			        end)

		end, parameters.Attributes, parameters.Size)
	end,
}
